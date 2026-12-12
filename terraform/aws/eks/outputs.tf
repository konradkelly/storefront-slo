output "region" {
  value = var.region
}

output "cluster_name" {
  value = aws_eks_cluster.main.name
}

output "kubernetes_version" {
  value = aws_eks_cluster.main.version
}

output "vpc_id" {
  value       = aws_vpc.main.id
  description = "For the AWS Load Balancer Controller, which can't read it from instance metadata (hop limit 1)."
}

output "nlb_eip_allocation_ids" {
  value       = join(",", aws_eip.nlb[*].allocation_id)
  description = "The NLB's Elastic IPs, one per zone, for the Gateway's Service annotation."
}

output "nlb_public_ip" {
  value       = aws_eip.nlb[0].public_ip
  description = "The storefront answers on http://<this>/products, the monitoring UIs on <name>.<this>.sslip.io."
}

output "nat_public_ip" {
  value       = aws_eip.nat.public_ip
  description = "Every outbound connection from the cluster comes from this address."
}

output "db_nlb_private_ips" {
  value       = [for r in aws_ec2_subnet_cidr_reservation.fixed : cidrhost(r.cidr_block, 10)]
  description = "The database NLB's addresses (x.x.x.250), which k8s/overlays/k3s and k8s/overlays/eks name."
}

output "domain" {
  value       = var.domain
  description = "The storefront's public name (dns.tf), shared with the other cluster through weighted records."
}

output "cluster_arn" {
  value       = aws_eks_cluster.main.arn
  description = "What an ARC zonal shift names (scripts/experiments/eks-zone-failure.sh)."
}

output "private_subnets" {
  value       = { for s in aws_subnet.private : s.availability_zone => s.id }
  description = "The nodes' subnet in each zone: the one the zone-failure experiment cuts off."
}

output "zone_failure_nacl_id" {
  value       = aws_network_acl.zone_failure.id
  description = "The deny-all network ACL the zone-failure experiment moves a private subnet onto."
}
