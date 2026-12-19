#!/bin/bash
# Manages the FinLens trial runtime on the findb bastion through SSM Run Command
# (FDB-TASK-12, FDB-ADR-46). Run from a repository checkout with Terraform initialised in infra/
# (AWS CloudShell, Linux or macOS). Nothing secret is sent or printed: the bastion reads the
# FinLens key and the loader password from Secrets Manager itself.
#
#   ./scripts/bastion_ssm.sh install          # install or update venv, helper, units and loader code (ingest/)
#   ./scripts/bastion_ssm.sh check            # self-check: packages, secrets readable, database (no FinLens call)
#   ./scripts/bastion_ssm.sh run [ARGS...]    # start one run now (in the background on the bastion)
#   ./scripts/bastion_ssm.sh status           # service and timer state, last 100 log lines
#   ./scripts/bastion_ssm.sh timer-on|timer-off
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF="$ROOT/infra"
for cmd in terraform aws jq tar base64; do
  command -v "$cmd" >/dev/null || { echo "Missing command '$cmd'" >&2; exit 1; }
done

out() { terraform -chdir="$TF" output -raw "$1"; }
REGION="$(out region)"
BASTION="$(out bastion_id)"
UNIT=findb-finlens-trial

send() { # send COMMENT TIMEOUT_SECONDS SCRIPT
  local req id status
  req="$(jq -n --arg id "$BASTION" --arg c "$1" --arg t "$2" --arg s "$3" \
    '{InstanceIds: [$id], DocumentName: "AWS-RunShellScript", Comment: $c,
      TimeoutSeconds: 600, Parameters: {commands: [$s], executionTimeout: [$t]}}')"
  id="$(aws ssm send-command --region "$REGION" --cli-input-json "$req" --query Command.CommandId --output text)"
  echo "SSM command $id sent to $BASTION; waiting..." >&2
  for _ in $(seq 1 $(( $2 / 5 + 24 ))); do
    sleep 5
    status="$(aws ssm get-command-invocation --region "$REGION" --command-id "$id" --instance-id "$BASTION" \
      --query Status --output text 2>/dev/null || echo Pending)"
    case "$status" in Pending|InProgress|Delayed) ;; *) break ;; esac
  done
  aws ssm get-command-invocation --region "$REGION" --command-id "$id" --instance-id "$BASTION" \
    --query '[Status, StandardOutputContent, StandardErrorContent]' --output json \
    | jq -r '"Status: \(.[0])\n--- stdout ---\n\(.[1])\n--- stderr ---\n\(.[2])"'
  [ "$status" = "Success" ]
}

case "${1:-}" in
  install)
    WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
    cp -r "$ROOT/scripts/bastion" "$WORK/bundle"
    if [ -d "$ROOT/ingest" ]; then
      mkdir -p "$WORK/bundle/app" && cp -r "$ROOT/ingest" "$WORK/bundle/app/ingest"
      find "$WORK/bundle/app" \( -name __pycache__ -o -name '*.pyc' -o -name '.env' -o -name '*.toml' \) -prune -exec rm -rf {} +
    fi
    # No macOS metadata in the bundle: AppleDouble (._*) files, .DS_Store, extended attributes.
    find "$WORK/bundle" \( -name '._*' -o -name .DS_Store \) -exec rm -f {} +
    B64="$(COPYFILE_DISABLE=1 tar -C "$WORK/bundle" -czf - . | base64 | tr -d '\n')"
    if [ "${#B64}" -gt 60000 ]; then echo "Bundle too large for one Run Command (${#B64} bytes)" >&2; exit 1; fi
    SCRIPT="set -euo pipefail
D=\$(mktemp -d /var/tmp/findb-install.XXXXXX); trap 'rm -rf \"\$D\"' EXIT
echo '$B64' | base64 -d | tar -xzf - -C \"\$D\"
export FINDB_REGION='$REGION'
export FINDB_FINLENS_SECRET='$(out finlens_api_key_secret_name)'
export FINDB_LOADER_SECRET='$(terraform -chdir="$TF" output -json app_secret_names | jq -r .loader)'
export FINDB_LOG_GROUP='$(out finlens_trial_log_group)'
export FINDB_ALERT_TOPIC_ARN='$(out alerts_topic_arn)'
export FINDB_RAW_BUCKET='$(out raw_bucket)'
${FINDB_LOADER_MODULE:+export FINDB_LOADER_MODULE='$FINDB_LOADER_MODULE'}
bash \"\$D/install_finlens_runtime.sh\""
    send "FDB-TASK-12 install FinLens trial runtime" 1800 "$SCRIPT"
    ;;
  check)
    send "FDB-TASK-12 runtime self-check" 300 "cd /var/lib/findb-finlens-trial && runuser -u findb -- env -i HOME=/var/lib/findb-finlens-trial PATH=/usr/bin:/bin bash -c 'set -a; . /opt/findb/etc/finlens-trial.env; set +a; exec /opt/findb/venv/bin/python -I -m findb_runtime check'"
    ;;
  run)
    shift
    ARGS=""
    for a in "$@"; do
      [[ "$a" =~ ^[A-Za-z0-9_.,=:/-]+$ ]] || { echo "Unsupported characters in argument: $a" >&2; exit 2; }
      ARGS+=" $a"
    done
    # The wrapper reads this run's arguments from a root-owned file; the unit removes it after the run.
    send "FDB-TASK-12 start FinLens trial run" 120 "set -euo pipefail
if systemctl is-active --quiet $UNIT.service; then echo 'A run is already in progress' >&2; exit 1; fi
printf '%s\\n' '${ARGS# }' > /run/$UNIT.args && chmod 644 /run/$UNIT.args
systemctl start --no-block $UNIT.service
echo 'Started; follow with: ./scripts/bastion_ssm.sh status'"
    ;;
  status)
    send "FDB-TASK-12 runtime status" 120 "systemctl status --no-pager $UNIT.service $UNIT.timer || true; journalctl -u $UNIT.service -n 100 --no-pager"
    ;;
  timer-on)
    send "FDB-TASK-12 enable FinLens trial timer" 120 "systemctl enable --now $UNIT.timer && systemctl list-timers --no-pager $UNIT.timer"
    ;;
  timer-off)
    send "FDB-TASK-12 disable FinLens trial timer" 120 "systemctl disable --now $UNIT.timer; systemctl is-enabled $UNIT.timer || true"
    ;;
  *)
    sed -n '2,13p' "$0"; exit 2
    ;;
esac
