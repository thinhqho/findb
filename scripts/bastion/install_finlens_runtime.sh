#!/bin/bash
# Installs the FinLens trial runtime on the findb bastion (FDB-TASK-12, FDB-ADR-46).
# Run as root on the bastion, normally through scripts/bastion_ssm.sh install (SSM Run Command),
# which ships this directory and passes the settings below as environment variables.
# Safe to run again: it rebuilds the venv only when the lock file changes, never touches
# Tailscale or the weekly dump, and leaves the timer in whatever state it is (disabled at first).
#
# Required environment (non-secret): FINDB_REGION, FINDB_FINLENS_SECRET, FINDB_LOADER_SECRET,
# FINDB_LOG_GROUP, FINDB_ALERT_TOPIC_ARN, FINDB_RAW_BUCKET. Optional: FINDB_LOADER_MODULE.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE=/opt/findb
VENV="$BASE/venv"
LOCK="$SRC/requirements-finlens-trial.txt"
PYTHON=python3.12

for v in FINDB_REGION FINDB_FINLENS_SECRET FINDB_LOADER_SECRET FINDB_LOG_GROUP FINDB_ALERT_TOPIC_ARN FINDB_RAW_BUCKET; do
  [ -n "${!v:-}" ] || { echo "Missing $v" >&2; exit 2; }
done
FINDB_LOADER_MODULE="${FINDB_LOADER_MODULE:-ingest.finlens_trial}"
[[ "$FINDB_LOADER_MODULE" =~ ^[A-Za-z_][A-Za-z0-9_.]*$ ]] || { echo "Bad FINDB_LOADER_MODULE" >&2; exit 2; }

[ "$(uname -m)" = "aarch64" ] || { echo "Expected an aarch64 (t4g) bastion" >&2; exit 2; }

# 1. Python 3.12 from the Amazon Linux 2023 repository
if ! command -v "$PYTHON" >/dev/null; then
  dnf install -y --setopt=install_weak_deps=False python3.12 python3.12-pip
fi

# 2. Service account: no login shell, no home directory
id findb >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /sbin/nologin findb

install -d -m 755 -o root -g root "$BASE" "$BASE/bin" "$BASE/lib" "$BASE/etc" "$BASE/app"

# 3. Virtual environment with hash-pinned wheels only; rebuilt only when the lock file changes
WANT="$(sha256sum "$LOCK" | cut -d' ' -f1)"
HAVE="$(cat "$VENV/.findb-lock-sha256" 2>/dev/null || true)"
if [ "$WANT" != "$HAVE" ]; then
  NEW="$VENV.new"
  rm -rf "$NEW"
  "$PYTHON" -m venv "$NEW"
  # /tmp is a small tmpfs on AL2023; pyarrow and numpy wheels are large
  TMPDIR=/var/tmp "$NEW/bin/python" -m pip install --quiet --no-cache-dir --disable-pip-version-check \
    --require-hashes --only-binary=:all: --no-deps -r "$LOCK"
  "$NEW/bin/python" -m pip check
  echo "$WANT" > "$NEW/.findb-lock-sha256"
  rm -rf "$VENV.old"
  [ -d "$VENV" ] && mv "$VENV" "$VENV.old"
  # The venv records its own path; build it at the final path by moving, then fix the scripts' shebangs.
  mv "$NEW" "$VENV"
  grep -rlZ "$NEW" "$VENV/bin" | xargs -0 -r sed -i "s#$NEW#$VENV#g"
  rm -rf "$VENV.old"
  echo "Venv built from lock $WANT"
else
  echo "Venv already matches lock $WANT"
fi
# findb_runtime and the loader code are importable with python -I (site .pth, not PYTHONPATH)
SITE="$("$VENV/bin/python" -I -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')"
printf '%s\n%s\n' "$BASE/lib" "$BASE/app" > "$SITE/findb.pth"

# 4. Runtime helper, run wrapper and loader code (if shipped in app/)
install -m 644 -o root -g root "$SRC/findb_runtime.py" "$BASE/lib/findb_runtime.py"
install -m 755 -o root -g root "$SRC/finlens-trial-run" "$BASE/bin/finlens-trial-run"
if [ -d "$SRC/app" ]; then
  rm -rf "$BASE/app.new" && cp -r "$SRC/app" "$BASE/app.new"
  chown -R root:root "$BASE/app.new" && chmod -R u=rwX,go=rX "$BASE/app.new"
  rm -rf "$BASE/app" && mv "$BASE/app.new" "$BASE/app"
  echo "Loader code installed under $BASE/app"
fi

# 5. Non-secret settings (no key, no password: those stay in Secrets Manager)
umask 022
cat > "$BASE/etc/finlens-trial.env" <<ENV
FINDB_REGION=$FINDB_REGION
FINDB_FINLENS_SECRET=$FINDB_FINLENS_SECRET
FINDB_LOADER_SECRET=$FINDB_LOADER_SECRET
FINDB_LOG_GROUP=$FINDB_LOG_GROUP
FINDB_ALERT_TOPIC_ARN=$FINDB_ALERT_TOPIC_ARN
FINDB_RAW_BUCKET=$FINDB_RAW_BUCKET
FINDB_RAW_PREFIX=raw/finlens/
FINDB_LOADER_MODULE=$FINDB_LOADER_MODULE
AWS_DEFAULT_REGION=$FINDB_REGION
ENV

# 6. systemd units; the timer is installed but never enabled here
install -m 644 "$SRC/findb-finlens-trial.service" /etc/systemd/system/findb-finlens-trial.service
install -m 644 "$SRC/findb-finlens-trial.timer" /etc/systemd/system/findb-finlens-trial.timer
systemctl daemon-reload
echo "Timer state: $(systemctl is-enabled findb-finlens-trial.timer 2>/dev/null || true)"

# 7. Self-check as the service account, in the service's environment (no FinLens API call)
mkdir -p /var/lib/findb-finlens-trial && chown findb:findb /var/lib/findb-finlens-trial && chmod 700 /var/lib/findb-finlens-trial
cd /var/lib/findb-finlens-trial
runuser -u findb -- env -i HOME=/var/lib/findb-finlens-trial PATH=/usr/bin:/bin \
  bash -c 'set -a; . /opt/findb/etc/finlens-trial.env; set +a; exec /opt/findb/venv/bin/python -I -m findb_runtime check'
