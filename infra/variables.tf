variable "project" {
  description = "Tên dự án: dùng làm tiền tố tên mọi tài nguyên và giá trị nhãn Project"
  type        = string
  default     = "findb"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,20}$", var.project))
    error_message = "Chỉ dùng chữ thường, số và dấu gạch ngang, 2–21 ký tự, bắt đầu bằng chữ."
  }
}

variable "owner" {
  description = "Người chịu trách nhiệm (giá trị nhãn Owner)"
  type        = string
  default     = "Thinh"
}

variable "environment" {
  description = "Môi trường (giá trị nhãn Environment)"
  type        = string
  default     = "prod"
}

variable "activate_cost_allocation_tag" {
  description = "Bật nhãn Project làm nhãn phân bổ chi phí trong Billing. Đặt true sau khi tạo hạ tầng khoảng 24 giờ (xem README)."
  type        = bool
  default     = false
}

variable "region" {
  description = "Vùng AWS"
  type        = string
  default     = "ap-southeast-1" # Singapore
}

variable "alert_email" {
  description = "Email nhận cảnh báo (ổ đĩa, CPU, chi phí). AWS sẽ gửi email xác nhận, cần bấm Confirm."
  type        = string
}

variable "db_instance_class" {
  description = "Cấu hình máy chủ database. Nâng lên db.t4g.large khi cần."
  type        = string
  default     = "db.t4g.medium"
}

variable "db_storage_gb" {
  description = "Dung lượng ổ đĩa ban đầu (GB)"
  type        = number
  default     = 100
}

variable "db_storage_max_gb" {
  description = "Dung lượng tối đa ổ đĩa được tự mở rộng (GB)"
  type        = number
  default     = 500
}

variable "backup_retention_days" {
  description = "Số ngày giữ bản sao lưu tự động"
  type        = number
  default     = 14
}

variable "monthly_budget_usd" {
  description = "Ngưỡng cảnh báo chi phí hằng tháng (USD)"
  type        = number
  default     = 250
}

variable "bastion_instance_type" {
  description = "EC2 instance type of the bastion (Tailscale subnet router and weekly pg_dump)"
  type        = string
  default     = "t4g.small"
}

variable "tailscale_authkey_secret_name" {
  description = "Name of the Secrets Manager secret holding the bastion's Tailscale auth key. Created outside Terraform."
  type        = string
  default     = "findb/tailscale-authkey"
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "finlens_api_key_secret_name" {
  description = "Name of the Secrets Manager secret holding the FinLens API key. Created outside Terraform."
  type        = string
  default     = "findb/finlens-api-key"
}
