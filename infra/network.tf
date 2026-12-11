# Mạng riêng: database nằm ở hai subnet không có đường ra internet;
# máy trung gian (bastion) nằm ở một subnet công khai nhưng không mở cổng vào nào.

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "${local.name}-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${local.name}-igw" }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, 0) # 10.20.0.0/24
  availability_zone       = data.aws_availability_zones.az.names[0]
  map_public_ip_on_launch = true
  tags                    = { Name = "${local.name}-public-a" }
}

# RDS yêu cầu nhóm subnet trải trên ít nhất hai vùng sẵn sàng, dù chỉ chạy một máy
resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 10 + count.index) # 10.20.10.0/24, 10.20.11.0/24
  availability_zone = data.aws_availability_zones.az.names[count.index]
  tags              = { Name = "${local.name}-private-${count.index}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  tags = { Name = "${local.name}-public-rt" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# Subnet riêng dùng bảng định tuyến mặc định của VPC: chỉ đi lại trong VPC, không ra internet.
# Quản lý nó trong Terraform để nó cũng mang nhãn của dự án.
resource "aws_default_route_table" "private" {
  default_route_table_id = aws_vpc.main.default_route_table_id
  tags                   = { Name = "${local.name}-private-rt" }
}

# Nhóm bảo mật mặc định của VPC: gỡ mọi quy tắc (không dùng) và gắn nhãn
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${local.name}-default-sg-unused" }
}

resource "aws_security_group" "bastion" {
  name        = "${local.name}-bastion"
  description = "May trung gian: khong mo cong vao; chi di ra"
  vpc_id      = aws_vpc.main.id

  egress {
    description = "HTTPS ra ngoai cho Session Manager, S3, Secrets Manager"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    description = "Cai goi phan mem (dnf qua HTTP)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  # Tailscale connects outbound only: control plane and DERP relays over HTTPS 443 (rule above),
  # direct WireGuard paths over UDP 41641 and NAT discovery (STUN) over UDP 3478. Replies return
  # through the stateful security group; no inbound rule is needed.
  egress {
    description = "Tailscale direct WireGuard connections"
    from_port   = 41641
    to_port     = 41641
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    description = "Tailscale STUN NAT discovery"
    from_port   = 3478
    to_port     = 3478
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    description = "PostgreSQL trong VPC"
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
  tags = { Name = "${local.name}-bastion-sg" }
}

resource "aws_security_group" "db" {
  name        = "${local.name}-db"
  description = "Database: chi nhan ket noi tu may trung gian"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "PostgreSQL tu may trung gian"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id]
  }
  tags = { Name = "${local.name}-db-sg" }
}
