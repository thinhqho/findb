#!/usr/bin/env bash
# Chạy ngay một bản sao lưu pg_dump lên S3 (ngoài lịch hằng tuần), ví dụ trước khi đổi cấu trúc database
source "$(dirname "$0")/_common.sh"
BASTION="$(terraform -chdir="$TF" output -raw bastion_id)"
CMD_ID="$(aws ssm send-command --region "$REGION" --instance-ids "$BASTION" --document-name AWS-RunShellScript \
  --parameters 'commands=["/usr/local/bin/findb-dump.sh"]' --query Command.CommandId --output text)"
echo "Đang sao lưu (mã lệnh $CMD_ID)..."
aws ssm wait command-executed --region "$REGION" --command-id "$CMD_ID" --instance-id "$BASTION" || true
aws ssm get-command-invocation --region "$REGION" --command-id "$CMD_ID" --instance-id "$BASTION" \
  --query '[Status, StandardOutputContent, StandardErrorContent]' --output text
