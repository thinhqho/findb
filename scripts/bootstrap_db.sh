#!/usr/bin/env bash
# Cài schema (sql/00–09) và tạo ba tài khoản đăng nhập. Chạy lại an toàn: bỏ qua phần đã có.
# Tuỳ chọn --test: chạy thêm bộ kiểm thử (tự ROLLBACK, không để lại dữ liệu).
source "$(dirname "$0")/_common.sh"
use_account admin
check_tunnel
psql -tAc "select 'Kết nối: ' || version()"

if [ "$(psql -tAc "select count(*) from pg_namespace where nspname = 'gov'")" = "1" ]; then
  echo "Schema đã có, bỏ qua bước cài."
else
  for f in "$ROOT"/sql/0*.sql; do
    echo "Chạy $(basename "$f")"
    psql -v ON_ERROR_STOP=1 -q -f "$f" >/dev/null
  done
fi

for acct in loader owner reader; do
  s="$(secret_json "$(app_secret "$acct")")"
  psql -v ON_ERROR_STOP=1 -q \
       -v name="$(echo "$s" | jq -r .username)" -v pass="$(echo "$s" | jq -r .password)" -v role="$(echo "$s" | jq -r .role)" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN IN ROLE %I', :'name', :'role')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'name') \gexec
SELECT format('ALTER ROLE %I PASSWORD %L', :'name', :'pass') \gexec
SQL
  echo "Tài khoản $(echo "$s" | jq -r .username) sẵn sàng"
done

if [ "${1:-}" = "--test" ]; then
  psql -q -f "$ROOT/tests/test_physical.sql" | grep -E 'FAIL|TỔNG'
fi
echo "Xong."
