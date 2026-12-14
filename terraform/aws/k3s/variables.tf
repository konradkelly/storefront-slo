variable "region" {
  type    = string
  default = "us-east-1"
}

variable "admin_cidrs" {
  type        = list(string)
  default     = []
  description = <<-EOT
    Who may reach the Kubernetes API (6443) and the Gateway (80). scripts/k3s-up.sh passes your current public IP
    as a /32. Empty (the default, used by the nightly destroy) opens nothing; reach the cluster through an SSM
    port-forward instead.
  EOT
}

variable "http_cidrs" {
  type        = list(string)
  default     = []
  description = <<-EOT
    Who else may reach the Gateway (80), but not the API: the load generator (terraform/aws/loadgen), which
    scripts/k3s-up.sh adds when it's up.
  EOT
}

variable "k3s_version" {
  type        = string
  default     = "v1.34.12+k3s1" # same Kubernetes minor as kind (kindest/node v1.34) and kubectl
  description = "Changing it replaces every node (user_data changes)."
}

variable "instance_type" {
  type    = string
  default = "t3.medium" # 2 vCPU / 4 GiB, for the agents
}

variable "server_instance_type" {
  type        = string
  default     = "t3.large" # 2 vCPU / 8 GiB
  description = <<-EOT
    The server runs the control plane as well as pods. On 2026-11-11 the k3s process alone used 1.9 GiB, which
    left a 4 GiB server under 800 MiB free with no load (docs/postmortems/2026-11-06-k3s-server-memory-thrash.md).
  EOT
}

variable "agent_count" {
  type        = number
  default     = 2
  description = "Agents are spread round-robin over the zones after the server's, so 2 agents = one node per zone."
}

variable "zone_count" {
  type    = number
  default = 3
}

variable "root_volume_gb" {
  type        = number
  default     = 30
  description = "Holds images and local-path volumes (Postgres data lives on this disk in 4a)."
}

variable "vpc_cidr" {
  type    = string
  default = "10.40.0.0/16"
}

variable "domain" {
  type        = string
  default     = "storefront-slo.click"
  description = <<-EOT
    The storefront's public name, a Route 53 hosted zone in this account (registered 2026-11-28). This stack adds
    its weighted A record to it (dns.tf). Empty: no record.
  EOT
}
