# Dùng chung cho các script: đọc thông tin hạ tầng từ Terraform
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF="$ROOT/infra"
LOCAL_PORT="${LOCAL_PORT:-5433}"
for cmd in terraform aws jq psql; do
  command -v "$cmd" >/dev/null || { echo "Thiếu lệnh '$cmd'. Xem mục Chuẩn bị trong infra/README.md"; exit 1; }
done
REGION="$(terraform -chdir="$TF" output -raw region)"

# Tên secret của tài khoản loader/owner/reader, đọc từ Terraform (đổi theo tên dự án)
app_secret() { terraform -chdir="$TF" output -json app_secret_names | jq -r --arg k "$1" '.[$k]'; }

secret_json() { aws secretsmanager get-secret-value --region "$REGION" --secret-id "$1" --query SecretString --output text; }

# use_account admin|loader|owner|reader : đặt biến môi trường PG* để psql kết nối qua đường hầm
use_account() {
  local s
  if [ "$1" = "admin" ]; then s="$(secret_json "$(terraform -chdir="$TF" output -raw master_secret_arn)")"
  else s="$(secret_json "$(app_secret "$1")")"; fi
  export PGUSER="$(echo "$s" | jq -r .username)" PGPASSWORD="$(echo "$s" | jq -r .password)"
  export PGHOST=localhost PGPORT="$LOCAL_PORT" PGDATABASE=findb PGSSLMODE=require
}

check_tunnel() {
  psql -tAc "select 1" >/dev/null 2>&1 || { echo "Không kết nối được. Đường hầm (scripts/tunnel.sh) đã mở ở cửa sổ khác chưa?"; exit 1; }
}
