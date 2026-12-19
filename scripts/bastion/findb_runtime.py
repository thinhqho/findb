"""Runtime helpers for the FinLens trial loader on the findb bastion (FDB-TASK-12, FDB-ADR-46).

The loader (FDB-TASK-10) gets its FinLens client and database connection only from here, so the
secret-handling rules of FDB-ADR-7 and review finding T1-10 hold in one place:

- Secrets are read from AWS Secrets Manager with boto3 and kept in memory only. They are never
  put in an environment variable, a file, a log, S3 or the database, and never printed.
- The FinLens key must be non-empty. The SDK's fallbacks (FINLENS_API_KEY and finlens.toml or
  ~/.config/finlens/config.toml profiles) must be absent, so the key in use is always the secret.
- FINLENS_BASE_URL and every other FINLENS_* variable are removed, and base_url is pinned, so the
  key can only be sent to the FinLens production endpoint.
- Uncaught exceptions are logged as a plain traceback (never with frame locals), and anything
  that looks like a FinLens key is redacted from logs.

Command line (run with the trial venv's python, always with -I):

  python -I -m findb_runtime check            # environment, packages, secrets, database (no FinLens call)
  python -I -m findb_runtime redact            # copy stdin to stdout with FinLens keys redacted
  python -I -m findb_runtime ship-log FILE STREAM
  python -I -m findb_runtime alert SUBJECT MESSAGE
"""

from __future__ import annotations

import json
import logging
import os
import re
import sys
import time
import traceback
from pathlib import Path
from typing import Any

# SDK default endpoint of finlens 1.5.0 (finlens._core.config.DEFAULT_BASE_URL), pinned so that no
# environment variable or config file can redirect the key elsewhere.
FINLENS_BASE_URL = "https://api-py.finlens.vn/v1"
FINLENS_SDK_VERSION = "1.5.0"

# Non-secret configuration, written by install_finlens_runtime.sh into /opt/findb/etc/finlens-trial.env
# and loaded into the environment by the run wrapper.
REGION = os.environ.get("FINDB_REGION", "ap-southeast-1")
FINLENS_SECRET = os.environ.get("FINDB_FINLENS_SECRET", "findb/finlens-api-key")
LOADER_SECRET = os.environ.get("FINDB_LOADER_SECRET", "findb/loader")
LOG_GROUP = os.environ.get("FINDB_LOG_GROUP", "/findb/finlens-trial")
ALERT_TOPIC_ARN = os.environ.get("FINDB_ALERT_TOPIC_ARN", "")

# FinLens keys start with "flk_" (SDK README). Redact anything of that shape, whatever its length.
_KEY_PATTERN = re.compile(r"flk_[A-Za-z0-9_\-]+")
REDACTED = "flk_[REDACTED]"

log = logging.getLogger("findb.runtime")


class RuntimeConfigError(RuntimeError):
    """The runtime is not in the state the secret-handling rules require."""


# --------------------------------------------------------------------------- redaction and logging


def redact(text: str) -> str:
    return _KEY_PATTERN.sub(REDACTED, text)


class RedactingFilter(logging.Filter):
    def filter(self, record: logging.LogRecord) -> bool:
        record.msg = redact(record.getMessage())
        record.args = None
        return True


class _PlainFormatter(logging.Formatter):
    """Formats exceptions with the standard traceback, which never includes frame locals."""

    def formatException(self, ei: Any) -> str:  # noqa: N802 (logging API name)
        return redact("".join(traceback.format_exception(ei[0], ei[1], ei[2])))


def configure_logging(level: int = logging.INFO) -> None:
    """Root logging to stderr with key redaction; uncaught exceptions are logged without locals."""
    handler = logging.StreamHandler(sys.stderr)
    handler.setFormatter(_PlainFormatter("%(asctime)s %(levelname)s %(name)s %(message)s"))
    handler.addFilter(RedactingFilter())
    root = logging.getLogger()
    root.handlers[:] = [handler]
    root.setLevel(level)

    def _excepthook(exc_type: Any, exc: BaseException, tb: Any) -> None:
        logging.getLogger("findb").critical("uncaught exception", exc_info=(exc_type, exc, tb))

    sys.excepthook = _excepthook


# --------------------------------------------------------------------------- AWS


def _boto3_client(service: str) -> Any:
    import boto3

    return boto3.session.Session(region_name=REGION).client(service)


def _read_secret(secret_id: str) -> str:
    resp = _boto3_client("secretsmanager").get_secret_value(SecretId=secret_id)
    value = resp.get("SecretString")
    if not isinstance(value, str):
        raise RuntimeConfigError(f"secret {secret_id} has no string value")
    return value


# --------------------------------------------------------------------------- FinLens


def _finlens_config_files() -> list[Path]:
    """Config files the SDK may read instead of, or in addition to, the arguments we pass."""
    candidates = [Path.cwd() / "finlens.toml"]
    home = os.environ.get("HOME")
    if home:
        candidates.append(Path(home) / ".config" / "finlens" / "config.toml")
    xdg = os.environ.get("XDG_CONFIG_HOME")
    if xdg:
        candidates.append(Path(xdg) / "finlens" / "config.toml")
    return [p for p in candidates if p.exists()]


def scrub_finlens_environment() -> list[str]:
    """Remove every FINLENS_* variable (API key, base URL, CA bundle, ...). Returns the names removed."""
    removed = sorted(k for k in os.environ if k.upper().startswith("FINLENS_"))
    for k in removed:
        del os.environ[k]
    return removed


def assert_finlens_fallbacks_absent() -> None:
    scrub_finlens_environment()
    found = _finlens_config_files()
    if found:
        # Paths only; the files are never opened here.
        raise RuntimeConfigError("FinLens config file present, remove it: " + ", ".join(map(str, found)))


def _finlens_key() -> str:
    raw = _read_secret(FINLENS_SECRET)
    key = raw.strip()
    if key.startswith("{"):
        # Also accept a JSON secret of the form {"api_key": "..."}.
        try:
            key = str(json.loads(key).get("api_key", "")).strip()
        except (ValueError, AttributeError):
            key = ""
    if not key or any(c.isspace() for c in key):
        raise RuntimeConfigError(f"secret {FINLENS_SECRET} is empty or malformed")
    return key


def finlens_client(**kwargs: Any) -> Any:
    """A FinLens client with the key from Secrets Manager and the pinned production endpoint.

    kwargs are passed to finlens.client (for example timeout, max_retries, deadline);
    api_key, base_url, profile and ca_bundle cannot be overridden.
    """
    forbidden = {"api_key", "base_url", "profile", "ca_bundle"} & kwargs.keys()
    if forbidden:
        raise RuntimeConfigError("not allowed here: " + ", ".join(sorted(forbidden)))
    assert_finlens_fallbacks_absent()

    import finlens

    if finlens.__version__ != FINLENS_SDK_VERSION:
        raise RuntimeConfigError(f"finlens {finlens.__version__} installed, {FINLENS_SDK_VERSION} required")
    client = finlens.client(_finlens_key(), base_url=FINLENS_BASE_URL, **kwargs)
    return client


# --------------------------------------------------------------------------- database


RDS_CA_BUNDLE = os.environ.get("FINDB_RDS_CA_BUNDLE", "/opt/findb/etc/rds-ca-bundle.pem")
_LOADER_FIXED = {"host", "hostaddr", "port", "dbname", "user", "password", "passfile", "service",
                 "sslmode", "sslrootcert", "sslcert", "sslkey", "sslnegotiation", "conninfo", "dsn"}


def loader_connect(**kwargs: Any) -> Any:
    """A psycopg connection as findb_loader (role app_loader), credentials from findb/loader.

    The secret holds the RDS host and port 5432, which the bastion reaches directly. The server
    certificate is verified against the RDS CA bundle (sslmode=verify-full). Connection target,
    credentials and TLS settings cannot be overridden; other kwargs (for example autocommit,
    options) are passed to psycopg.connect.
    """
    forbidden = _LOADER_FIXED & {k.lower() for k in kwargs}
    if forbidden:
        raise RuntimeConfigError("not allowed here: " + ", ".join(sorted(forbidden)))
    if not Path(RDS_CA_BUNDLE).is_file():
        raise RuntimeConfigError(f"RDS CA bundle missing: {RDS_CA_BUNDLE}")
    import psycopg

    s = json.loads(_read_secret(LOADER_SECRET))
    params = {
        "application_name": "findb-finlens-trial",
        "connect_timeout": 15,
        **kwargs,
        "host": s["host"],
        "port": int(s.get("port", 5432)),
        "dbname": s.get("dbname", "findb"),
        "user": s["username"],
        "password": s["password"],
        "sslmode": "verify-full",
        "sslrootcert": RDS_CA_BUNDLE,
    }
    try:
        return psycopg.connect(**params)
    finally:
        s = params = None  # noqa: F841 (drop references to the password)


# --------------------------------------------------------------------------- CloudWatch and SNS

_MAX_BATCH_BYTES = 900_000  # PutLogEvents limit is 1,048,576 bytes including 26 bytes per event
_MAX_BATCH_EVENTS = 5_000
_MAX_EVENT_BYTES = 200_000


def ship_log(path: str, stream: str) -> int:
    """Upload a run's output file to the trial log group, one event per line. Returns events sent."""
    logs = _boto3_client("logs")
    try:
        logs.create_log_stream(logGroupName=LOG_GROUP, logStreamName=stream)
    except logs.exceptions.ResourceAlreadyExistsException:
        pass
    now = int(time.time() * 1000)
    batch: list[dict[str, Any]] = []
    size = sent = 0

    def flush() -> None:
        nonlocal batch, size, sent
        if batch:
            logs.put_log_events(logGroupName=LOG_GROUP, logStreamName=stream, logEvents=batch)
            sent += len(batch)
        batch, size = [], 0

    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            # Limits are in UTF-8 bytes (Vietnamese text is 2-3 bytes per character): cut the
            # encoded line, dropping any partial character at the cut.
            raw = redact(line.rstrip("\n")).encode("utf-8")[:_MAX_EVENT_BYTES]
            msg = raw.decode("utf-8", "ignore") or " "
            n = len(msg.encode("utf-8")) + 26
            if size + n > _MAX_BATCH_BYTES or len(batch) >= _MAX_BATCH_EVENTS:
                flush()
            batch.append({"timestamp": now, "message": msg})
            size += n
    flush()
    return sent


def alert(subject: str, message: str) -> None:
    """Publish to the findb alert topic. Never include data values or secrets in the message."""
    if not ALERT_TOPIC_ARN:
        raise RuntimeConfigError("FINDB_ALERT_TOPIC_ARN is not set")
    _boto3_client("sns").publish(TopicArn=ALERT_TOPIC_ARN, Subject=redact(subject)[:100], Message=redact(message))


# --------------------------------------------------------------------------- self-check


def check() -> int:
    """Checks the runtime without calling FinLens. Prints only pass/fail lines, never a secret."""
    failures = 0

    def report(name: str, ok: bool, detail: str = "") -> None:
        nonlocal failures
        failures += 0 if ok else 1
        print(f"{'ok  ' if ok else 'FAIL'} {name}{': ' + detail if detail else ''}")

    removed = scrub_finlens_environment()
    report("no FINLENS_* environment variables", not removed, ", ".join(removed))
    files = _finlens_config_files()
    report("no finlens.toml / config.toml", not files, ", ".join(map(str, files)))
    report("python 3.12", sys.version_info[:2] == (3, 12), sys.version.split()[0])
    try:
        import finlens
        import pandas
        import psycopg
        import pyarrow

        report("finlens " + FINLENS_SDK_VERSION, finlens.__version__ == FINLENS_SDK_VERSION, finlens.__version__)
        report("pandas / pyarrow / psycopg import", True, f"{pandas.__version__} / {pyarrow.__version__} / {psycopg.__version__}")
    except Exception as e:  # noqa: BLE001
        report("packages import", False, type(e).__name__)
    try:
        _finlens_key()
        report(f"secret {FINLENS_SECRET} readable and non-empty", True)
    except Exception as e:  # noqa: BLE001
        report(f"secret {FINLENS_SECRET} readable and non-empty", False, type(e).__name__)
    try:
        with loader_connect() as conn:
            user = conn.execute("select current_user").fetchone()[0]
        report("database connection as loader (verify-full)", True, user)
    except Exception as e:  # noqa: BLE001
        report("database connection as loader (verify-full)", False, type(e).__name__)
    report("RDS CA bundle installed", Path(RDS_CA_BUNDLE).is_file(), RDS_CA_BUNDLE)
    report("alert topic configured", bool(ALERT_TOPIC_ARN))
    print(f"FinLens endpoint pinned to {FINLENS_BASE_URL}")
    return 1 if failures else 0


def main(argv: list[str]) -> int:
    configure_logging()
    cmd = argv[0] if argv else "check"
    if cmd == "check":
        return check()
    if cmd == "redact":
        for line in sys.stdin:
            sys.stdout.write(redact(line))
            sys.stdout.flush()
        return 0
    if cmd == "ship-log" and len(argv) == 3:
        print(f"shipped {ship_log(argv[1], argv[2])} lines to {LOG_GROUP}:{argv[2]}")
        return 0
    if cmd == "alert" and len(argv) == 3:
        alert(argv[1], argv[2])
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
