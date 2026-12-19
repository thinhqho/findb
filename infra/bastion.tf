# Bastion: Tailscale subnet router to the database (primary access path), with AWS Session Manager
# as the fallback (no SSH port, no SSH key). It also runs the weekly pg_dump to S3.

data "aws_ssm_parameter" "al2023_arm" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

# Tailscale subnet router: the bastion advertises only the database subnets and the VPC DNS resolver.
# These routes must match the Tailscale ACL (tag:findb).
locals {
  tailscale_routes = [
    # 10.20.10.0/23: both private (database) subnets
    cidrsubnet(var.vpc_cidr, 7, 5),
    # 10.20.0.2/32: VPC DNS resolver, target of the tailnet split DNS
    "${cidrhost(var.vpc_cidr, 2)}/32",
  ]
}

# The auth key secret is created and filled by Thinh outside Terraform; Terraform only reads its ARN.
data "aws_secretsmanager_secret" "tailscale_authkey" {
  name = var.tailscale_authkey_secret_name
}

resource "aws_iam_role" "bastion" {
  name = "${local.name}-bastion"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.bastion.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "backup" {
  name = "${local.name}-weekly-dump"
  role = aws_iam_role.bastion.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadMasterSecret"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [aws_db_instance.main.master_user_secret[0].secret_arn]
      },
      {
        Sid      = "WriteBackups"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = ["${aws_s3_bucket.b["backup"].arn}/weekly/*"]
      }
    ]
  })
}

resource "aws_iam_role_policy" "tailscale_authkey" {
  name = "${local.name}-tailscale-authkey"
  role = aws_iam_role.bastion.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ReadTailscaleAuthKey"
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = [data.aws_secretsmanager_secret.tailscale_authkey.arn]
    }]
  })
}

resource "aws_iam_instance_profile" "bastion" {
  name = "${local.name}-bastion"
  role = aws_iam_role.bastion.name
}

resource "aws_instance" "bastion" {
  ami                    = data.aws_ssm_parameter.al2023_arm.value
  instance_type          = var.bastion_instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.bastion.id]
  iam_instance_profile   = aws_iam_instance_profile.bastion.name
  source_dest_check      = false # required for a Tailscale subnet router to forward traffic

  metadata_options {
    http_tokens = "required" # IMDSv2
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  user_data = templatefile("${path.module}/bastion_user_data.sh.tftpl", {
    region               = var.region
    db_host              = aws_db_instance.main.address
    secret_arn           = aws_db_instance.main.master_user_secret[0].secret_arn
    bucket               = aws_s3_bucket.b["backup"].bucket
    tailscale_secret_arn = data.aws_secretsmanager_secret.tailscale_authkey.arn
    tailscale_routes     = join(",", local.tailscale_routes)
  })
  # A user data change replaces the instance. This is safe: the bastion keeps no state,
  # and user data reinstalls the weekly dump timer and joins Tailscale with the current auth key.
  user_data_replace_on_change = true

  # The role must be able to read the auth key before the first boot runs user data.
  depends_on = [aws_iam_role_policy.tailscale_authkey]

  lifecycle {
    ignore_changes = [ami] # không tự thay máy khi AWS ra AMI mới
  }

  tags        = { Name = "${local.name}-bastion" }
  volume_tags = merge(local.tags, { Name = "${local.name}-bastion-root" }) # ổ đĩa không tự nhận default_tags
}
