# Máy trung gian nhỏ: laptop kết nối database qua AWS Session Manager (không mở cổng SSH, không cần khoá SSH).
# Máy này cũng chạy bản sao lưu pg_dump hằng tuần lên S3.

data "aws_ssm_parameter" "al2023_arm" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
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

resource "aws_iam_instance_profile" "bastion" {
  name = "${local.name}-bastion"
  role = aws_iam_role.bastion.name
}

resource "aws_instance" "bastion" {
  ami                    = data.aws_ssm_parameter.al2023_arm.value
  instance_type          = "t4g.nano"
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.bastion.id]
  iam_instance_profile   = aws_iam_instance_profile.bastion.name

  metadata_options {
    http_tokens = "required" # IMDSv2
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  user_data = templatefile("${path.module}/bastion_user_data.sh.tftpl", {
    region     = var.region
    db_host    = aws_db_instance.main.address
    secret_arn = aws_db_instance.main.master_user_secret[0].secret_arn
    bucket     = aws_s3_bucket.b["backup"].bucket
  })
  user_data_replace_on_change = true

  lifecycle {
    ignore_changes = [ami] # không tự thay máy khi AWS ra AMI mới
  }

  tags        = { Name = "${local.name}-bastion" }
  volume_tags = merge(local.tags, { Name = "${local.name}-bastion-root" }) # ổ đĩa không tự nhận default_tags
}
