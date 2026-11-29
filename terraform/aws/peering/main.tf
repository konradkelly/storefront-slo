# Found by the Name tags the two stacks give them (terraform/aws/k3s/network.tf, terraform/aws/eks/network.tf).
data "aws_vpc" "k3s" {
  tags = { Name = "storefront-k3s" }
}

data "aws_vpc" "eks" {
  tags = { Name = "storefront-eks" }
}

data "aws_route_table" "k3s" {
  vpc_id = data.aws_vpc.k3s.id
  tags   = { Name = "storefront-k3s-public" } # the k3s nodes' only route table
}

data "aws_route_table" "eks_private" {
  vpc_id = data.aws_vpc.eks.id
  tags   = { Name = "storefront-eks-private" } # the nodes', the pods' and the internal NLB's
}

# Same account and region, so it's accepted here.
resource "aws_vpc_peering_connection" "k3s_eks" {
  vpc_id      = data.aws_vpc.k3s.id
  peer_vpc_id = data.aws_vpc.eks.id
  auto_accept = true
  tags        = { Name = "storefront-k3s-eks" }
}

# Routes both ways, whole VPC to whole VPC. What may actually cross is decided at the other end: the database NLB's
# security group admits only the k3s VPC (k8s/overlays/eks/db-cross-cluster.yaml), and the k3s nodes' security group
# admits nothing from EKS.
resource "aws_route" "k3s_to_eks" {
  route_table_id            = data.aws_route_table.k3s.id
  destination_cidr_block    = data.aws_vpc.eks.cidr_block
  vpc_peering_connection_id = aws_vpc_peering_connection.k3s_eks.id
}

resource "aws_route" "eks_to_k3s" {
  route_table_id            = data.aws_route_table.eks_private.id
  destination_cidr_block    = data.aws_vpc.k3s.cidr_block
  vpc_peering_connection_id = aws_vpc_peering_connection.k3s_eks.id
}

output "peering_connection_id" {
  value = aws_vpc_peering_connection.k3s_eks.id
}
