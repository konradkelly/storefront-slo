# Karpenter (the zone-failure experiment, docs/eks.md): nodes on demand, in whichever zone a Pending pod can use.
#
# The managed node group (eks.tf) stays as the baseline: 3 nodes, one per zone, holding everything on a normal day,
# Karpenter's own controller included (it never runs on a node it made). Karpenter only adds nodes when pods can't be
# scheduled, such as when a zone fails and its pods don't fit on the two nodes left. Its NodePool and EC2NodeClass are
# in k8s/cluster/eks/karpenter.yaml, and its chart in k8s/platform (values-eks.yaml).
#
# Adapted from Karpenter's own CloudFormation template for v1.15.3, with these differences:
#   https://raw.githubusercontent.com/aws/karpenter-provider-aws/v1.15.3/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml
#   - The instance profile is made here, not by Karpenter (EC2NodeClass spec.instanceProfile). One that Karpenter
#     made would outlive the nightly destroy, which never talks to Kubernetes, and the node role couldn't be deleted
#     while it is still in a profile. So the controller gets no instance profile permissions beyond reading one.
#   - No interruption queue (SQS and four EventBridge rules). It warns of Spot interruptions and scheduled
#     maintenance, and these nodes are on demand and live for hours, so it would be four more resources for the
#     nightly destroy to handle and nothing to show for them.
#   - The zonal shift permission is kept: with an ARC zonal shift started on the cluster, Karpenter stops launching
#     into that zone (settings.enableZonalShift, k8s/monitoring/karpenter-values.yaml).

locals {
  karpenter_node_name = "${var.cluster_name}-karpenter-node"
  # What every resource Karpenter launches is tagged with. The node lifecycle statements require these tags.
  karpenter_owned = "kubernetes.io/cluster/${var.cluster_name}"
}

# --- Karpenter's nodes -----------------------------------------------------------------------------------------------

# A role of their own, not the node group's: EKS made an access entry for the node group's role, and a second access
# entry for the same role would conflict. The same four policies.
resource "aws_iam_role" "karpenter_node" {
  name               = local.karpenter_node_name
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_role_policy_attachment" "karpenter_node" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
  ])
  role       = aws_iam_role.karpenter_node.name
  policy_arn = each.value
}

# Named in k8s/cluster/eks/karpenter.yaml, so the name is fixed.
resource "aws_iam_instance_profile" "karpenter_node" {
  name = local.karpenter_node_name
  role = aws_iam_role.karpenter_node.name
}

# Lets a node with this role join the cluster (the system:nodes group).
resource "aws_eks_access_entry" "karpenter_node" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_iam_role.karpenter_node.arn
  type          = "EC2_LINUX"
}

# Karpenter finds the subnets (network.tf) and the security group for its nodes by this tag. The group is the one EKS
# made for the cluster, which the node group's nodes use too: the same rules for both kinds of node.
resource "aws_ec2_tag" "karpenter_cluster_sg" {
  resource_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}

# --- The controller --------------------------------------------------------------------------------------------------

resource "aws_iam_role" "karpenter" {
  name               = "${var.cluster_name}-karpenter"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "karpenter" {
  name = "karpenter-controller"
  role = aws_iam_role.karpenter.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Launching: the AMI, subnets and security groups may be anything Karpenter discovered; what it launches must
      # carry this cluster's tags, and it may only change or terminate what carries them.
      {
        Sid    = "AllowScopedEC2InstanceAccessActions"
        Effect = "Allow"
        Resource = [
          "arn:aws:ec2:${var.region}::image/*",
          "arn:aws:ec2:${var.region}::snapshot/*",
          "arn:aws:ec2:${var.region}:*:security-group/*",
          "arn:aws:ec2:${var.region}:*:subnet/*",
          "arn:aws:ec2:${var.region}:*:capacity-reservation/*",
          "arn:aws:ec2:${var.region}:*:placement-group/*",
        ]
        Action = ["ec2:RunInstances", "ec2:CreateFleet"]
      },
      {
        Sid      = "AllowScopedEC2LaunchTemplateAccessActions"
        Effect   = "Allow"
        Resource = "arn:aws:ec2:${var.region}:*:launch-template/*"
        Action   = ["ec2:RunInstances", "ec2:CreateFleet"]
        Condition = {
          StringEquals = { "aws:ResourceTag/${local.karpenter_owned}" = "owned" }
          StringLike   = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid    = "AllowScopedEC2InstanceActionsWithTags"
        Effect = "Allow"
        Resource = [
          "arn:aws:ec2:${var.region}:*:fleet/*",
          "arn:aws:ec2:${var.region}:*:instance/*",
          "arn:aws:ec2:${var.region}:*:volume/*",
          "arn:aws:ec2:${var.region}:*:network-interface/*",
          "arn:aws:ec2:${var.region}:*:launch-template/*",
          "arn:aws:ec2:${var.region}:*:spot-instances-request/*",
        ]
        Action = ["ec2:RunInstances", "ec2:CreateFleet", "ec2:CreateLaunchTemplate"]
        Condition = {
          StringEquals = {
            "aws:RequestTag/${local.karpenter_owned}" = "owned"
            "aws:RequestTag/eks:eks-cluster-name"     = var.cluster_name
          }
          StringLike = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid    = "AllowScopedResourceCreationTagging"
        Effect = "Allow"
        Resource = [
          "arn:aws:ec2:${var.region}:*:fleet/*",
          "arn:aws:ec2:${var.region}:*:instance/*",
          "arn:aws:ec2:${var.region}:*:volume/*",
          "arn:aws:ec2:${var.region}:*:network-interface/*",
          "arn:aws:ec2:${var.region}:*:launch-template/*",
          "arn:aws:ec2:${var.region}:*:spot-instances-request/*",
        ]
        Action = "ec2:CreateTags"
        Condition = {
          StringEquals = {
            "aws:RequestTag/${local.karpenter_owned}" = "owned"
            "aws:RequestTag/eks:eks-cluster-name"     = var.cluster_name
            "ec2:CreateAction"                        = ["RunInstances", "CreateFleet", "CreateLaunchTemplate"]
          }
          StringLike = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid      = "AllowScopedResourceTagging"
        Effect   = "Allow"
        Resource = "arn:aws:ec2:${var.region}:*:instance/*"
        Action   = "ec2:CreateTags"
        Condition = {
          StringEquals                = { "aws:ResourceTag/${local.karpenter_owned}" = "owned" }
          StringLike                  = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
          StringEqualsIfExists        = { "aws:RequestTag/eks:eks-cluster-name" = var.cluster_name }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["eks:eks-cluster-name", "karpenter.sh/nodeclaim", "Name"] }
        }
      },
      {
        Sid    = "AllowScopedDeletion"
        Effect = "Allow"
        Resource = [
          "arn:aws:ec2:${var.region}:*:instance/*",
          "arn:aws:ec2:${var.region}:*:launch-template/*",
        ]
        Action = ["ec2:TerminateInstances", "ec2:RebootInstances", "ec2:DeleteLaunchTemplate"]
        Condition = {
          StringEquals = { "aws:ResourceTag/${local.karpenter_owned}" = "owned" }
          StringLike   = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
        }
      },
      # Handing the node role to the instances it launches, through the profile above.
      {
        Sid       = "AllowPassingInstanceRole"
        Effect    = "Allow"
        Resource  = aws_iam_role.karpenter_node.arn
        Action    = "iam:PassRole"
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
      {
        Sid      = "AllowAPIServerEndpointDiscovery"
        Effect   = "Allow"
        Resource = aws_eks_cluster.main.arn
        Action   = "eks:DescribeCluster"
      },
      {
        Sid       = "AllowZonalShiftStatusReadOnly"
        Effect    = "Allow"
        Resource  = "*"
        Action    = "arc-zonal-shift:GetManagedResource"
        Condition = { StringEquals = { "arc-zonal-shift:ResourceIdentifier" = aws_eks_cluster.main.arn } }
      },
      # Reading what it can launch, and where.
      {
        Sid      = "AllowRegionalReadActions"
        Effect   = "Allow"
        Resource = "*"
        Action = [
          "ec2:DescribeCapacityReservations",
          "ec2:DescribeImages",
          "ec2:DescribeInstances",
          "ec2:DescribeInstanceStatus",
          "ec2:DescribeInstanceTypeOfferings",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplates",
          "ec2:DescribePlacementGroups",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeSpotPriceHistory",
          "ec2:DescribeSubnets",
        ]
        Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
      },
      {
        Sid      = "AllowSSMReadActions"
        Effect   = "Allow"
        Resource = "arn:aws:ssm:${var.region}::parameter/aws/service/*"
        Action   = "ssm:GetParameter"
      },
      {
        Sid      = "AllowPricingReadActions"
        Effect   = "Allow"
        Resource = "*"
        Action   = "pricing:GetProducts"
      },
      {
        Sid      = "AllowUnscopedInstanceProfileListAction"
        Effect   = "Allow"
        Resource = "*"
        Action   = "iam:ListInstanceProfiles"
      },
      {
        Sid      = "AllowInstanceProfileReadActions"
        Effect   = "Allow"
        Resource = aws_iam_instance_profile.karpenter_node.arn
        Action   = "iam:GetInstanceProfile"
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "karpenter" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "karpenter" # the chart's default name
  role_arn        = aws_iam_role.karpenter.arn
}
