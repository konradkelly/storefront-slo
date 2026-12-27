#!/bin/bash
# Removes the k3s-EKS VPC peering (terraform/aws/peering). A no-op when there is none. k3s-down.sh and eks-down.sh run
# it first, so neither VPC is deleted with the peering and its routes still pointing at it; the nightly destroy runs
# those two at once, so it waits for the other's lock instead of failing.
#   bash scripts/peering-down.sh
set -euo pipefail
cd "$(dirname "$0")/.."
tf() { terraform -chdir=terraform/aws/peering "$@"; }
source scripts/lib/tfstate.sh # state_list
account=$(aws sts get-caller-identity --query Account --output text)
tf init -input=false -reconfigure -backend-config="bucket=storefront-pulse-tfstate-$account" >/dev/null
resources=$(state_list) # its own line: under set -e, an unreadable state stops here
if [ -z "$resources" ]; then
  echo "No VPC peering to remove."
  exit 0
fi
if tf destroy -input=false -auto-approve -lock-timeout=10m; then
  exit 0
fi
# Destroy looks both VPCs up, so it fails if one is already gone. Then delete the peering and its routes by hand,
# and forget them: a route into a peering that's gone is a blackhole, harmless, and goes with its VPC.
echo "terraform destroy failed (a VPC already gone?): deleting the peering with the AWS CLI instead"
for pcx in $(aws ec2 describe-vpc-peering-connections --filters Name=tag:Name,Values=storefront-k3s-eks \
    Name=status-code,Values=active,pending-acceptance --query 'VpcPeeringConnections[].VpcPeeringConnectionId' --output text); do
  aws ec2 delete-vpc-peering-connection --vpc-peering-connection-id "$pcx" >/dev/null && echo "deleted $pcx"
done
# With a lock timeout: the other down script may be running this at the same time (2026-11-28, the state lock).
for r in $(tf state list); do tf state rm -lock-timeout=10m "$r" >/dev/null; done
