#!/usr/bin/env bash
# Tạo bucket S3 lưu trạng thái Terraform (chạy một lần, trước terraform init) và ghi file infra/backend.hcl
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGION="${AWS_REGION:-ap-southeast-1}"
PROJECT="${PROJECT:-findb}"
ACCT="$(aws sts get-caller-identity --query Account --output text)"
B="$PROJECT-tfstate-$ACCT"
if aws s3api head-bucket --bucket "$B" 2>/dev/null; then
  echo "Bucket $B đã có"
else
  aws s3api create-bucket --bucket "$B" --region "$REGION" --create-bucket-configuration LocationConstraint="$REGION" >/dev/null
  echo "Đã tạo bucket $B"
fi
aws s3api put-public-access-block --bucket "$B" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$B" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-bucket-tagging --bucket "$B" --tagging "TagSet=[{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=script},{Key=Owner,Value=Thinh},{Key=Environment,Value=prod},{Key=TerraformPath,Value=findb/scripts/create_state_bucket.sh},{Key=Purpose,Value=Terraform state}]"
cat > "$ROOT/infra/backend.hcl" <<HCL
bucket       = "$B"
key          = "$PROJECT/infra.tfstate"
region       = "$REGION"
encrypt      = true
use_lockfile = true
HCL
echo "Đã ghi infra/backend.hcl"
