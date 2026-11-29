# EKS's weighted A record on the storefront's name (slice 5, docs/eks.md "The traffic ramp"); terraform/aws/k3s/dns.tf
# has k3s's and the reasoning. It's created with weight 0, so a new EKS gets no traffic: the EKS app writes only to its
# own database, which takes writes only once scripts/db-switchover.sh has made it the primary. scripts/traffic-ramp.sh
# owns the weight after that.
data "aws_route53_zone" "storefront" {
  count        = var.domain == "" ? 0 : 1
  name         = var.domain
  private_zone = false
}

resource "aws_route53_record" "storefront" {
  count          = var.domain == "" ? 0 : 1
  zone_id        = data.aws_route53_zone.storefront[0].zone_id
  name           = var.domain
  type           = "A"
  set_identifier = "eks"
  records        = aws_eip.nlb[*].public_ip # the NLB's, one per zone; a client picks one
  ttl            = 10

  weighted_routing_policy {
    weight = 0
  }

  lifecycle {
    ignore_changes = [weighted_routing_policy]
  }
}
