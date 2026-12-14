# One t3.small in a public subnet of its own VPC, with a fixed address and no inbound access at all: no SSH, no open
# port. scripts/loadgen.sh starts and stops k6 through SSM Run Command. Costs about $0.026/hr (the instance $0.0208,
# its public IPv4 $0.005); the nightly destroy removes it unless `make keep` is set.

data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

# --- Network ---------------------------------------------------------------------------------------------------------

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true # k6 resolves storefront-slo.click through the VPC's resolver, every 10 s (DNS_TTL)
  enable_dns_hostnames = true
  tags                 = { Name = "storefront-loadgen" }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "storefront-loadgen" }
}

resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.main.id
  availability_zone = sort(data.aws_availability_zones.available.names)[0]
  cidr_block        = var.vpc_cidr
  tags              = { Name = "storefront-loadgen-public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = { Name = "storefront-loadgen-public" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# The VPC's default security group allows all traffic between its members. Empty it, so nothing can fall back on it.
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id
}

resource "aws_security_group" "loadgen" {
  name        = "storefront-loadgen"
  description = "k6 load generator: outbound only"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "storefront-loadgen" }
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.loadgen.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "the storefront, GitHub (the k6 download), Grafana Cloud, SSM"
}

# --- Identity --------------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "loadgen" {
  name               = "storefront-loadgen"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

# SSM: Run Command (scripts/loadgen.sh) and Session Manager, with port 22 closed.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.loadgen.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Grafana Cloud's remote-write URL and credentials (scripts/secrets-push.sh), read when k6 starts, so they're never in
# user data. SecureString parameters use the AWS-managed aws/ssm key, whose policy lets any principal in the account
# decrypt through Parameter Store, so no kms:Decrypt here.
resource "aws_iam_role_policy" "read_grafana_cloud" {
  name = "read-grafana-cloud"
  role = aws_iam_role.loadgen.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/storefront/grafana-cloud/*"
    }]
  })
}

resource "aws_iam_instance_profile" "loadgen" {
  name = "storefront-loadgen"
  role = aws_iam_role.loadgen.name
}

# --- The instance ----------------------------------------------------------------------------------------------------

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# Fixed, so the clusters' load balancers can admit it by address: eks-up.sh and k3s-up.sh find it by its Name tag.
resource "aws_eip" "loadgen" {
  domain = "vpc"
  tags   = { Name = "storefront-loadgen" }
}

resource "aws_instance" "loadgen" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.loadgen.id]
  iam_instance_profile   = aws_iam_instance_profile.loadgen.name
  # Its outbound traffic leaves from the Elastic IP once associated. Until then (the first seconds of boot) it has
  # none, so the boot script retries the k6 download until it gets through.
  associate_public_ip_address = false

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    region      = var.region
    k6_version  = var.k6_version
    k6_sha256   = var.k6_sha256
    checkout_js = base64gzip(file("${path.module}/../../../loadtest/checkout.js"))
  })
  user_data_replace_on_change = true # a changed checkout.js means a new instance; the Elastic IP stays

  # Standard credits: k6 here never needs a burst, and unlimited mode would bill for one that a bug caused.
  credit_specification {
    cpu_credits = "standard"
  }

  metadata_options {
    http_tokens = "required" # IMDSv2 only
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  tags = { Name = "storefront-loadgen" }

  lifecycle {
    ignore_changes = [ami] # a newer AL2023 image must not replace it mid-soak
  }
}

resource "aws_eip_association" "loadgen" {
  instance_id   = aws_instance.loadgen.id
  allocation_id = aws_eip.loadgen.id
}
