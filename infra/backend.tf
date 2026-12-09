# Trạng thái Terraform lưu trong S3 (bucket findb-tfstate-<mã tài khoản>, tạo một lần bằng scripts/create_state_bucket.sh)
# để không mất khi đổi máy hoặc khi CloudShell bị dọn. Khởi tạo: terraform init -backend-config=backend.hcl
terraform {
  backend "s3" {}
}
