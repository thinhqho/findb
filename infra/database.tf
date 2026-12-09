resource "aws_db_subnet_group" "main" {
  name       = local.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_parameter_group" "pg16" {
  name   = "${local.name}-pg16"
  family = "postgres16"

  parameter {
    name         = "rds.force_ssl" # bắt buộc kết nối mã hoá
    value        = "1"
    apply_method = "pending-reboot" # tham số tĩnh: AWS chỉ nhận kiểu áp dụng này
  }
  parameter {
    name  = "log_min_duration_statement" # ghi lại truy vấn chạy quá 2 giây
    value = "2000"
  }
}

resource "aws_db_instance" "main" {
  identifier     = local.name
  engine         = "postgres"
  engine_version = "16"
  instance_class = var.db_instance_class

  db_name  = "findb"
  username = "findb_admin"
  # Mật khẩu quản trị do AWS tạo, lưu và tự xoay vòng trong Secrets Manager
  manage_master_user_password = true

  allocated_storage     = var.db_storage_gb
  max_allocated_storage = var.db_storage_max_gb
  storage_type          = "gp3"
  storage_encrypted     = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = false
  parameter_group_name   = aws_db_parameter_group.pg16.name

  backup_retention_period    = var.backup_retention_days
  backup_window              = "18:00-19:00"         # UTC = 01:00–02:00 giờ Việt Nam
  maintenance_window         = "sun:19:30-sun:20:30" # UTC = 02:30–03:30 sáng thứ Hai giờ Việt Nam
  auto_minor_version_upgrade = true
  copy_tags_to_snapshot      = true

  performance_insights_enabled          = true
  performance_insights_retention_period = 7 # mức miễn phí

  tags = { Name = local.name }

  deletion_protection       = true # phải tắt thủ công trước khi xoá được
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.name}-final"
}
