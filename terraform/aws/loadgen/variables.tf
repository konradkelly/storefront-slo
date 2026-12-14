variable "region" {
  type    = string
  default = "us-east-1"
}

variable "instance_type" {
  type        = string
  default     = "t3.small"
  description = "k6 at 5 VUs (about 4 req/s) uses a few percent of one vCPU. 2 GiB leaves room for a 30-hour run."
}

variable "k6_version" {
  type        = string
  default     = "2.3.0" # the same as the grafana/k6 image everywhere else (docker-compose.yml, k8s/loadtest)
  description = "Changing it (and k6_sha256) replaces the instance (user_data changes)."
}

variable "k6_sha256" {
  type        = string
  default     = "39c3117b6af817592dcd0ce4242105c0a7af10948c2a425306f0be8f7a8a8ab1"
  description = "SHA-256 of k6-v<version>-linux-amd64.tar.gz, from the release's k6-v<version>-checksums.txt."
}

variable "vpc_cidr" {
  type        = string
  default     = "10.60.0.0/24" # apart from k3s (10.40.0.0/16) and EKS (10.50.0.0/16), though nothing peers with it
  description = "One public subnet takes all of it."
}
