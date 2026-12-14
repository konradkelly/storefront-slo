# The load generator for the cutover and its soak (Phase 4b, docs/eks.md "The load generator"): one small instance
# that runs loadtest/checkout.js against storefront-slo.click, so the load doesn't depend on a laptop staying on.
# Its own stack, because it comes up before both clusters (their load balancers admit its address) and outlives
# either. Run through scripts/loadgen.sh, which passes the state bucket as -backend-config.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {
    key          = "loadgen/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "storefront-pulse", Stack = "loadgen", ManagedBy = "terraform" }
  }
}

data "aws_caller_identity" "current" {}
