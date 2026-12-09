# Ba tài khoản đăng nhập cho công việc hằng ngày (không dùng tài khoản quản trị).
# Mật khẩu sinh ngẫu nhiên, lưu trong Secrets Manager; scripts/bootstrap_db.sh tạo người dùng tương ứng trong database.

locals {
  app_users = {
    loader = "app_loader" # nạp dữ liệu
    owner  = "app_owner"  # giải quyết xung đột, nhập danh mục
    reader = "app_reader" # chỉ đọc (trợ lý AI, công cụ phân tích)
  }
}

resource "random_password" "app" {
  for_each = local.app_users
  length   = 32
  special  = false
}

resource "aws_secretsmanager_secret" "app" {
  for_each                = local.app_users
  name                    = "${local.name}/${each.key}"
  description             = "Tai khoan findb_${each.key} (vai tro ${each.value})"
  recovery_window_in_days = 7
}

resource "aws_secretsmanager_secret_version" "app" {
  for_each  = local.app_users
  secret_id = aws_secretsmanager_secret.app[each.key].id
  secret_string = jsonencode({
    username = "findb_${each.key}"
    password = random_password.app[each.key].result
    role     = each.value
    host     = aws_db_instance.main.address
    port     = 5432
    dbname   = "findb"
  })
}
