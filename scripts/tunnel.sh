#!/usr/bin/env bash
# Mở đường hầm từ laptop (cổng 5433) tới database qua máy trung gian. Giữ cửa sổ này mở trong lúc làm việc; Ctrl+C để đóng.
source "$(dirname "$0")/_common.sh"
BASTION="$(terraform -chdir="$TF" output -raw bastion_id)"
DBHOST="$(terraform -chdir="$TF" output -raw db_host)"
echo "Đường hầm: localhost:$LOCAL_PORT → $DBHOST:5432 (Ctrl+C để đóng)"
aws ssm start-session --region "$REGION" --target "$BASTION" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "{\"host\":[\"$DBHOST\"],\"portNumber\":[\"5432\"],\"localPortNumber\":[\"$LOCAL_PORT\"]}"
