# The VPC peering between the k3s and EKS VPCs, for the cutover (Phase 4b slice 5, docs/eks.md): the k3s app writes to
# the EKS database while traffic moves. Its own stack, because it needs both VPCs and each comes and goes on its own.
# scripts/peering-up.sh applies it once both exist; peering-down.sh, which both down scripts run first, destroys it.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {
    key          = "peering/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "storefront-pulse", Stack = "peering", ManagedBy = "terraform" }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}
