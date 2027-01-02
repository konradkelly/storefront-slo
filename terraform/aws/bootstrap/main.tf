# Account-level pieces that outlive any cluster: the Terraform state bucket, the database's backup bucket, the cost
# budget, and the role GitHub Actions assumes (OIDC, no stored keys) for the nightly destroy. Applied once by hand;
# `make down` never touches it.
#
# State for this stack is local (terraform.tfstate here, gitignored): it creates the bucket the other stacks keep
# their state in. Losing it is recoverable with `terraform import`. Everything here costs ~$0 per month.
#
#   cd terraform/aws/bootstrap && terraform init && terraform apply

terraform {
  required_version = ">= 1.10" # S3 backend native locking (use_lockfile) in the stacks that use this bucket
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "storefront-pulse", Stack = "bootstrap", ManagedBy = "terraform" }
  }
}

data "aws_caller_identity" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  state_bucket = "storefront-pulse-tfstate-${local.account_id}"
}

# --- Terraform state -------------------------------------------------------------------------------------------------

resource "aws_s3_bucket" "state" {
  bucket = local.state_bucket
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" } # a bad apply can be undone by restoring the previous state version
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration { noncurrent_days = 30 }
  }
}

# --- Backups ---------------------------------------------------------------------------------------------------------

# Postgres base backups and WAL archive (CloudNativePG + Barman Cloud plugin, k8s/overlays/k3s/backups.yaml) and the
# Grafana snapshots. Here and not in terraform/aws/k3s so they outlive `make down` and the nightly destroy: the next
# `make up` restores the database from this archive (docs/k3s.md). No force_destroy, so destroying this stack fails
# while the bucket holds anything. `make wipe-db` is how to start with an empty database.
resource "aws_s3_bucket" "backups" {
  # Must match destinationPath in k8s/overlays/k3s/backups.yaml.
  bucket = "storefront-k3s-backups-${local.account_id}"
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket                  = aws_s3_bucket.backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

# --- Cost guardrail --------------------------------------------------------------------------------------------------

resource "aws_budgets_budget" "monthly" {
  name         = "storefront-pulse-monthly"
  budget_type  = "COST"
  limit_amount = var.monthly_budget_usd
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = [50, 80, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_email]
    }
  }

  # Forecast catches "I forgot to run make down" days before the actual spend does.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_email]
  }
}

# --- GitHub Actions → AWS through OIDC -------------------------------------------------------------------------------

# An account has one provider per issuer URL, and this account already has GitHub's, so look it up instead of
# creating it. Set create_github_oidc_provider = true in a fresh account.
data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_github_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  github_oidc_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
}

# Only workflows on this repo's main branch can assume the role. Scheduled runs always use the default branch, so
# the nightly destroy matches; a pull request (sub = repo:...:pull_request) never does.
data "aws_iam_policy_document" "github_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_oidc_subject_prefix}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "github_k3s" {
  name                 = "storefront-k3s-github"
  description          = "GitHub Actions (main branch) manages the k3s, EKS and load generator stacks: nightly destroy"
  assume_role_policy   = data.aws_iam_policy_document.github_trust.json
  max_session_duration = 3600
}

# Enough to refresh and destroy the k3s, EKS, peering and load generator stacks (terraform/aws/k3s, eks, peering,
# loadgen), and nothing outside them where IAM allows scoping: IAM, S3, SSM and EKS are limited to the stacks' names,
# and load balancers to the ones the EKS cluster's controller tagged. EC2 is limited to the region and to what the
# stacks use; only instances, volumes and tags are limited by tag.
# Tighten further if this account ever holds anything that matters.
data "aws_iam_policy_document" "github_k3s" {
  statement {
    sid     = "StateBucket"
    actions = ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      aws_s3_bucket.state.arn,
      "${aws_s3_bucket.state.arn}/k3s/*",
      "${aws_s3_bucket.state.arn}/eks/*",
      "${aws_s3_bucket.state.arn}/peering/*",
      "${aws_s3_bucket.state.arn}/loadgen/*",
    ]
  }
  # The cluster and everything under it: node groups, add-ons, access entries, Pod Identity associations.
  statement {
    sid = "EKSCluster"
    actions = [
      "eks:Create*", "eks:Update*", "eks:Delete*", "eks:Describe*", "eks:List*",
      "eks:TagResource", "eks:UntagResource", "eks:CancelUpdate", "eks:StartInsightsRefresh",
    ]
    resources = [
      "arn:aws:eks:${var.region}:${local.account_id}:cluster/storefront-eks",
      "arn:aws:eks:${var.region}:${local.account_id}:*/storefront-eks/*", # node groups, add-ons, access entries, ...
    ]
  }
  # AWS's documentation disagrees on whether CreateCluster can be limited to a cluster's name, so this allows it by the
  # tag Terraform gives everything (versions.tf). Tagging it needs eks:TagResource, which is limited to the name.
  statement {
    sid       = "EKSCreateCluster"
    actions   = ["eks:CreateCluster"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.region]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/Project"
      values   = ["storefront-pulse"]
    }
  }
  # These have no resource to limit them to.
  statement {
    sid       = "EKSLookups"
    actions   = ["eks:DescribeAddonVersions", "eks:DescribeAddonConfiguration", "eks:DescribeClusterVersions", "eks:ListClusters"]
    resources = ["*"]
  }
  # Creating a cluster or node group hands it a role, and checks for the roles EKS itself uses.
  statement {
    sid       = "EKSPassRole"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/storefront-eks-*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["eks.amazonaws.com", "pods.eks.amazonaws.com", "ec2.amazonaws.com"]
    }
  }
  statement {
    sid     = "EKSServiceRoles"
    actions = ["iam:GetRole", "iam:CreateServiceLinkedRole"]
    resources = [
      "arn:aws:iam::${local.account_id}:role/aws-service-role/eks.amazonaws.com/*",
      "arn:aws:iam::${local.account_id}:role/aws-service-role/eks-nodegroup.amazonaws.com/*",
    ]
  }
  # scripts/eks-down.sh deletes the load balancers Kubernetes created, which Terraform doesn't own. Describe calls
  # can't be scoped; deletes only reach what carries the cluster's tag.
  statement {
    sid       = "ELBDescribe"
    actions   = ["elasticloadbalancing:Describe*"]
    resources = ["*"]
  }
  statement {
    sid       = "ELBDeleteTagged"
    actions   = ["elasticloadbalancing:DeleteLoadBalancer", "elasticloadbalancing:DeleteTargetGroup"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/elbv2.k8s.aws/cluster"
      values   = ["storefront-eks"]
    }
  }
  statement {
    sid       = "EC2Read"
    actions   = ["ec2:Describe*", "ec2:GetSubnetCidrReservations"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.region]
    }
  }
  # What the EKS stack needs to create, change and delete its network and launch templates, and the other stacks to
  # delete theirs. RunInstances is for EKS: creating a node group from a launch template requires it.
  statement {
    sid = "EC2Stacks"
    actions = [
      "ec2:CreateVpc", "ec2:ModifyVpcAttribute", "ec2:DeleteVpc", "ec2:DeleteVpcPeeringConnection",
      "ec2:CreateSubnet", "ec2:ModifySubnetAttribute", "ec2:DeleteSubnet",
      "ec2:CreateSubnetCidrReservation", "ec2:DeleteSubnetCidrReservation",
      "ec2:CreateRouteTable", "ec2:DeleteRouteTable", "ec2:CreateRoute", "ec2:ReplaceRoute", "ec2:DeleteRoute",
      "ec2:AssociateRouteTable", "ec2:ReplaceRouteTableAssociation", "ec2:DisassociateRouteTable",
      "ec2:CreateInternetGateway", "ec2:AttachInternetGateway", "ec2:DetachInternetGateway", "ec2:DeleteInternetGateway",
      "ec2:CreateNatGateway", "ec2:DeleteNatGateway",
      "ec2:AllocateAddress", "ec2:AssociateAddress", "ec2:DisassociateAddress", "ec2:ReleaseAddress",
      "ec2:CreateVpcEndpoint", "ec2:ModifyVpcEndpoint", "ec2:DeleteVpcEndpoints",
      "ec2:CreateSecurityGroup", "ec2:DeleteSecurityGroup", "ec2:ModifySecurityGroupRules",
      "ec2:AuthorizeSecurityGroupIngress", "ec2:AuthorizeSecurityGroupEgress",
      "ec2:RevokeSecurityGroupIngress", "ec2:RevokeSecurityGroupEgress",
      "ec2:CreateNetworkAcl", "ec2:DeleteNetworkAcl", "ec2:CreateNetworkAclEntry", "ec2:DeleteNetworkAclEntry",
      "ec2:ReplaceNetworkAclAssociation", "ec2:DetachNetworkInterface", "ec2:DeleteNetworkInterface",
      "ec2:CreateLaunchTemplate", "ec2:CreateLaunchTemplateVersion", "ec2:ModifyLaunchTemplate",
      "ec2:DeleteLaunchTemplate", "ec2:DeleteLaunchTemplateVersions",
      "ec2:RunInstances",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.region]
    }
  }
  # Instances and volumes hold data, so only the ones the stacks or the cluster tagged. eks-down.sh finds them by the
  # same tags.
  statement {
    sid       = "EC2TerminateStackInstances"
    actions   = ["ec2:TerminateInstances"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = ["storefront-pulse"]
    }
  }
  statement {
    sid       = "EC2TerminateKarpenterInstances"
    actions   = ["ec2:TerminateInstances"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/kubernetes.io/cluster/storefront-eks"
      values   = ["owned"]
    }
  }
  statement {
    sid       = "EC2DeleteClusterVolumes"
    actions   = ["ec2:DeleteVolume"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:volume/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/storefront/cluster"
      values   = ["storefront-eks"]
    }
  }
  # Tags decide what the statements above can delete, so: only while creating something, on what the stacks already
  # own, or Karpenter's one tag on the cluster's security group (terraform/aws/eks/karpenter.tf).
  statement {
    sid       = "EC2TagOnCreate"
    actions   = ["ec2:CreateTags"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:*"]
    condition {
      test     = "Null"
      variable = "ec2:CreateAction"
      values   = ["false"]
    }
  }
  statement {
    sid       = "EC2TagStackResources"
    actions   = ["ec2:CreateTags", "ec2:DeleteTags"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = ["storefront-pulse"]
    }
  }
  statement {
    sid       = "EC2TagClusterSecurityGroup"
    actions   = ["ec2:CreateTags", "ec2:DeleteTags"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:security-group/*"]
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["karpenter.sh/discovery"]
    }
    condition {
      test     = "Null"
      variable = "aws:TagKeys"
      values   = ["false"]
    }
  }
  statement {
    sid     = "StackIAM"
    actions = ["iam:Get*", "iam:List*", "iam:Delete*", "iam:Detach*", "iam:Remove*", "iam:Tag*", "iam:Untag*"]
    resources = [
      # Named, not storefront-k3s-*: that would include this role itself.
      "arn:aws:iam::${local.account_id}:role/storefront-k3s-server",
      "arn:aws:iam::${local.account_id}:role/storefront-k3s-agent",
      "arn:aws:iam::${local.account_id}:instance-profile/storefront-k3s-*",
      "arn:aws:iam::${local.account_id}:user/storefront-k3s-*",
      "arn:aws:iam::${local.account_id}:policy/storefront-k3s-*",
      "arn:aws:iam::${local.account_id}:role/storefront-eks-*",
      "arn:aws:iam::${local.account_id}:instance-profile/storefront-eks-*", # Karpenter's nodes (terraform/aws/eks/karpenter.tf)
      "arn:aws:iam::${local.account_id}:policy/storefront-eks-*",
      "arn:aws:iam::${local.account_id}:role/storefront-loadgen",
      "arn:aws:iam::${local.account_id}:instance-profile/storefront-loadgen",
    ]
  }
  # Read only, so CI can't delete the database's backups. The nightly destroy doesn't touch this bucket, and the
  # workflow only downloads the Grafana snapshots from it.
  statement {
    sid       = "ReadBackups"
    actions   = ["s3:Get*", "s3:List*"]
    resources = [aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]
  }
  statement {
    sid       = "StackParameters"
    actions   = ["ssm:GetParameter*", "ssm:DeleteParameter*", "ssm:ListTagsForResource"]
    resources = ["arn:aws:ssm:${var.region}:${local.account_id}:parameter/storefront-k3s/*"]
  }
  statement {
    sid       = "Lookups"
    actions   = ["ssm:DescribeParameters", "sts:GetCallerIdentity"]
    resources = ["*"]
  }
  # AWS's public parameters only (the AL2023 AMI), not the storefront's secrets under /storefront/.
  statement {
    sid       = "PublicParameters"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:${var.region}::parameter/aws/service/*"]
  }
  # Each stack's weighted A record on the storefront's name (terraform/aws/{k3s,eks}/dns.tf). The destroy finds the
  # zone, reads the record and deletes it: only DELETE, only A records, only that one name, so CI can't point the
  # name anywhere. The zone itself (registered by hand, 2026-11-28) isn't in any stack.
  statement {
    sid       = "Route53Lookups"
    actions   = ["route53:ListHostedZones", "route53:ListHostedZonesByName", "route53:GetChange"]
    resources = ["*"]
  }
  statement {
    sid       = "Route53ReadZone"
    actions   = ["route53:GetHostedZone", "route53:ListResourceRecordSets", "route53:ListTagsForResource"]
    resources = [data.aws_route53_zone.storefront.arn]
  }
  statement {
    sid       = "Route53DeleteStorefrontRecords"
    actions   = ["route53:ChangeResourceRecordSets"]
    resources = [data.aws_route53_zone.storefront.arn]
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsActions"
      values   = ["DELETE"]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["A"]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsNormalizedRecordNames"
      values   = [var.domain]
    }
  }
}

data "aws_route53_zone" "storefront" {
  name         = var.domain
  private_zone = false
}

resource "aws_iam_role_policy" "github_k3s" {
  name   = "manage-k3s-stack"
  role   = aws_iam_role.github_k3s.id
  policy = data.aws_iam_policy_document.github_k3s.json
}
