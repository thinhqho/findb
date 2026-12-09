#!/usr/bin/env bash
# Liệt kê tài nguyên của dự án theo hai cách:
#   1. Danh sách Terraform đang quản lý (chính xác nhất)
#   2. Mọi tài nguyên trong tài khoản AWS mang nhãn Project của dự án (phát hiện thứ tạo thủ công, bên ngoài Terraform)
source "$(dirname "$0")/_common.sh"
PROJECT="$(terraform -chdir="$TF" output -json project_tags | jq -r .Project)"

echo "== Terraform đang quản lý =="
terraform -chdir="$TF" state list

echo
echo "== Mang nhãn Project=$PROJECT tại $REGION =="
aws resourcegroupstaggingapi get-resources --region "$REGION" --tag-filters "Key=Project,Values=$PROJECT" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' | sort

echo
echo "== Mang nhãn Project=$PROJECT, loại toàn cầu (IAM) =="
aws resourcegroupstaggingapi get-resources --region us-east-1 --tag-filters "Key=Project,Values=$PROJECT" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' | grep ':iam::' | sort || true
