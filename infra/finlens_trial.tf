# FinLens trial runtime on the bastion (FDB-TASK-12, FDB-ADR-46).
# The trial loader (FDB-TASK-10) runs on the bastion, inside the VPC. These resources give the
# bastion role the narrowly scoped access it needs and a dedicated log group. The Python runtime
# itself is installed by scripts/bastion_ssm.sh through SSM Run Command, not by user data, so
# nothing here changes the bastion instance.
# Long-term, the ingestion pipeline runs on ECS Fargate (Step 4); this policy is removed then.

# The FinLens API key secret is created and filled by Thinh outside Terraform; Terraform only
# reads its ARN. The findb/loader secret is managed in secrets.tf and referenced directly.
data "aws_secretsmanager_secret" "finlens_api_key" {
  name = var.finlens_api_key_secret_name
}

resource "aws_cloudwatch_log_group" "finlens_trial" {
  name              = "/${local.name}/finlens-trial"
  retention_in_days = 30
  tags              = { Name = "/${local.name}/finlens-trial" }
}

locals {
  # Raw-zone prefix of FinLens objects (FinLens mapping, data path step 1):
  # s3://<raw bucket>/raw/finlens/<dataset>/parquet/<yyyy>/<mm>/<dd>/<batch>.parquet plus a JSON sidecar.
  finlens_raw_prefix = "raw/finlens/"
}

resource "aws_iam_role_policy" "finlens_trial" {
  name = "${local.name}-finlens-trial"
  role = aws_iam_role.bastion.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ReadFinLensTrialSecrets"
        Effect = "Allow"
        Action = ["secretsmanager:GetSecretValue"]
        Resource = [
          data.aws_secretsmanager_secret.finlens_api_key.arn,
          aws_secretsmanager_secret.app["loader"].arn,
        ]
      },
      {
        # Write-only: the loader keeps idempotency in gov.raw_record (sha256 per object),
        # so it never needs to read or list the bucket. Versioning keeps any overwritten object.
        # AbortMultipartUpload lets boto3 clean up a failed multipart upload of a large file.
        Sid      = "WriteFinLensRawZone"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = ["${aws_s3_bucket.b["raw"].arn}/${local.finlens_raw_prefix}*"]
      },
      {
        Sid      = "WriteFinLensTrialLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = ["${aws_cloudwatch_log_group.finlens_trial.arn}:log-stream:*"]
      },
      {
        Sid      = "PublishFindbAlerts"
        Effect   = "Allow"
        Action   = ["sns:Publish"]
        Resource = [aws_sns_topic.alerts.arn]
      }
    ]
  })
}
