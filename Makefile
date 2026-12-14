# Thin wrappers over scripts/, so the scripts stay the single source of truth (and run without make:
# `bash scripts/k3s-up.sh`). On Windows, make comes from `winget install ezwinports.make`; run it from Git Bash.

SHELL := bash

.PHONY: help up down plan wipe-db keep unkeep kind-up argocd-kind eks-up eks-down eks-plan peering-up peering-down ramp loadgen-up loadgen-down load

help:
	@echo "make up            k3s on EC2 (Phase 4a): terraform apply, then Argo CD installs the rest. Costs ~\$$0.19/hr."
	@echo "make down          destroy the k3s environment (about \$$0/day; the database's backups stay)"
	@echo "make wipe-db       delete the database's backups, so the next make up starts empty"
	@echo "make plan          terraform plan for the k3s environment, no changes"
	@echo "make keep HOURS=72 skip the nightly destroy until then (a soak run; max 7 days)"
	@echo "make unkeep        nightly destroy applies again"
	@echo "make kind-up       local kind lab (Argo CD installs everything from GitHub main; REVISION=<branch> to change)"
	@echo "make argocd-kind   rerun only the Argo CD step on the kind lab"
	@echo "make eks-up        EKS (Phase 4b): cluster, then Argo CD installs the rest behind an NLB. Costs ~\$$0.33/hr."
	@echo "make eks-down      destroy the EKS environment, including volumes and load balancers Kubernetes made"
	@echo "make eks-plan      terraform plan for the EKS environment, no changes"
	@echo "make peering-up    peer the k3s and EKS VPCs, so the k3s app can write to the EKS database (the cutover)"
	@echo "make peering-down  remove the peering (both down targets do this first)"
	@echo "make ramp          move traffic to EKS by DNS weight, 10 -> 50 -> 100%, watching both SLOs (PERCENT=n: one step)"
	@echo "make loadgen-up    the k6 load generator on EC2, for the cutover and soak (before make up / eks-up). ~\$$0.026/hr"
	@echo "make load DURATION=30h  start k6 on it (VUS, PROFILE, BASE_URL optional); bash scripts/loadgen.sh status|stop"
	@echo "make loadgen-down  destroy the load generator"

up:
	bash scripts/k3s-up.sh

down:
	bash scripts/k3s-down.sh

plan:
	terraform -chdir=terraform/aws/k3s init -input=false -reconfigure \
	  -backend-config="bucket=storefront-pulse-tfstate-$$(aws sts get-caller-identity --query Account --output text)" >/dev/null
	terraform -chdir=terraform/aws/k3s plan -input=false

wipe-db:
	bash scripts/k3s-wipe-db.sh

# The nightly destroy (.github/workflows/k3s-nightly-destroy.yml) skips while K3S_KEEP_UNTIL is in the future.
keep:
	@test -n "$(HOURS)" || { echo "usage: make keep HOURS=72"; exit 1; }
	gh variable set K3S_KEEP_UNTIL --body "$$(date -u -d '+$(HOURS) hours' +%Y-%m-%dT%H:%M:%SZ)"
	@gh variable get K3S_KEEP_UNTIL

unkeep:
	gh variable delete K3S_KEEP_UNTIL

kind-up:
	bash scripts/kind-up.sh

argocd-kind:
	bash scripts/argocd-up.sh kind

eks-up:
	bash scripts/eks-up.sh

eks-down:
	bash scripts/eks-down.sh

eks-plan:
	terraform -chdir=terraform/aws/eks init -input=false -reconfigure \
	  -backend-config="bucket=storefront-pulse-tfstate-$$(aws sts get-caller-identity --query Account --output text)" >/dev/null
	terraform -chdir=terraform/aws/eks plan -input=false

peering-up:
	bash scripts/peering-up.sh

peering-down:
	bash scripts/peering-down.sh

ramp:
	bash scripts/traffic-ramp.sh $(PERCENT)

loadgen-up:
	bash scripts/loadgen.sh up

loadgen-down:
	bash scripts/loadgen.sh down

load:
	@test -n "$(DURATION)" || { echo "usage: make load DURATION=30h"; exit 1; }
	bash scripts/loadgen.sh start $(DURATION)
