terraform {
  required_version = ">= 1.10" # use_lockfile của backend S3 cần 1.10+
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 5.80" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

# Mọi tài nguyên của dự án mang cùng tiền tố tên (local.name) và cùng bộ nhãn dưới đây.
# Nhãn Project là dấu hiệu chính: lọc theo Project = findb để thấy toàn bộ tài nguyên và chi phí của dự án.
locals {
  name = var.project
  tags = {
    Project       = var.project
    Environment   = var.environment
    Owner         = var.owner
    ManagedBy     = "terraform"
    TerraformPath = "findb/infra"
    Purpose       = "Co so du lieu tai chinh Viet Nam"
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = local.tags
  }
}

data "aws_caller_identity" "me" {}
data "aws_availability_zones" "az" { state = "available" }
