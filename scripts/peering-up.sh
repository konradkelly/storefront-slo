#!/bin/bash
# Peers the k3s and EKS VPCs (terraform/aws/peering), for the cutover: the k3s app can then write to the EKS database
# while traffic moves (docs/eks.md, "The cutover"). Needs both up: make up, make eks-up. Free; cross-zone traffic over
# it costs $0.01/GB. scripts/peering-down.sh undoes it, and both down scripts run that first.
#   bash scripts/peering-up.sh
set -euo pipefail
cd "$(dirname "$0")/.."
tf() { terraform -chdir=terraform/aws/peering "$@"; }
account=$(aws sts get-caller-identity --query Account --output text)
tf init -input=false -reconfigure -backend-config="bucket=storefront-pulse-tfstate-$account" >/dev/null
tf apply -input=false -auto-approve
