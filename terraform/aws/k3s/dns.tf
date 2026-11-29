# The storefront's public name (slice 5, docs/eks.md "The traffic ramp"). Each cluster's stack owns one weighted A
# record on the same name, so the record exists exactly as long as the address it points at, and no destroy (the
# nightly one included) leaves the name pointing at a released IP. Route 53 answers each query with one record,
# chosen in proportion to the weights. terraform/aws/eks/dns.tf has EKS's, with weight 0.
#
# Terraform sets the weight only when it creates the record: scripts/traffic-ramp.sh owns it after that, and a rerun
# of make up leaves it alone.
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
  set_identifier = "k3s"
  records        = [aws_eip.server.public_ip]
  # Short, because the only client is k6 on your machine (the Gateway admits only your IP), behind one resolver: it
  # sees one answer per TTL, so 10 s gives 60 draws in a 10-minute step. The same in terraform/aws/eks/dns.tf.
  ttl = 10

  weighted_routing_policy {
    weight = 100 # all traffic, until the ramp moves it
  }

  lifecycle {
    ignore_changes = [weighted_routing_policy]
  }
}
