output "region" {
  value = var.region
}

output "db_host" {
  description = "Địa chỉ database (chỉ truy cập được từ trong VPC)"
  value       = aws_db_instance.main.address
}

output "bastion_id" {
  description = "Mã máy trung gian, dùng cho scripts/tunnel.sh"
  value       = aws_instance.bastion.id
}

output "master_secret_arn" {
  description = "Secret chứa tài khoản quản trị findb_admin"
  value       = aws_db_instance.main.master_user_secret[0].secret_arn
}

output "app_secret_names" {
  value = { for k, s in aws_secretsmanager_secret.app : k => s.name }
}

output "raw_bucket" {
  value = aws_s3_bucket.b["raw"].bucket
}

output "backup_bucket" {
  value = aws_s3_bucket.b["backup"].bucket
}

output "project_tags" {
  description = "Bộ nhãn gắn trên mọi tài nguyên của dự án"
  value       = local.tags
}

output "resource_group" {
  description = "Nhóm tài nguyên trong AWS Console (Resource Groups) liệt kê mọi tài nguyên của dự án"
  value       = aws_resourcegroups_group.project.name
}

output "finlens_api_key_secret_name" {
  description = "Secret holding the FinLens API key (read by the trial loader on the bastion)"
  value       = data.aws_secretsmanager_secret.finlens_api_key.name
}

output "finlens_trial_log_group" {
  description = "CloudWatch log group of the FinLens trial runs on the bastion"
  value       = aws_cloudwatch_log_group.finlens_trial.name
}

output "alerts_topic_arn" {
  description = "SNS topic for findb alerts (email to the alert address)"
  value       = aws_sns_topic.alerts.arn
}
