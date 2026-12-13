#!/bin/bash
# Phase 4b experiment (EKS): cut one zone off under load and log what users and the cluster saw (docs/eks.md, "The
# zone-failure experiment").
#
# The zone's private subnet moves onto a network ACL that denies everything (terraform/aws/eks/network.tf). Its nodes
# keep running, but nothing reaches them and they reach nothing: not the control plane, not the other zones, not the
# NAT gateway. Kubernetes sees the nodes go NotReady and evicts their pods after 5 minutes; whether the rest fits on
# the two zones left is up to the zone spread, the PDBs, CloudNativePG's failover and Karpenter. Then the subnet moves
# back, and the run watches the recovery.
#
#   bash scripts/experiments/eks-zone-failure.sh plan          # what runs in each zone; changes nothing
#   bash scripts/experiments/eks-zone-failure.sh us-east-1b    # the experiment, on that zone
#   bash scripts/experiments/eks-zone-failure.sh restore       # put every subnet back and end any zonal shift
#
# BASELINE_MIN (5), FAIL_MIN (20) and RECOVERY_MIN (15) set the phases: about 45 minutes. FAIL_MIN is long enough
# for the 5-minute eviction, a Karpenter node's launch, and Karpenter giving up on a node that can't join (15 minutes).
# ZONAL_SHIFT_MIN=N starts an ARC zonal shift away from the zone N minutes into the failure: the one manual step an
# operator would take (EKS drops the zone's endpoints, Karpenter stops launching there). Unset: no manual steps.
#
# Three probers (prober.py) run on this machine, one through each of the NLB's addresses, so a client that resolved
# the failed zone's address is told apart from the others. Run the load separately, against the domain, as for the
# traffic ramp (docs/eks.md); the experiment needs EKS's database to be the primary, or every checkout fails anyway.
# If the run is interrupted, its trap puts the subnet back; `restore` does it by hand, and so does make eks-down.
set -u
cd "$(dirname "$0")/../.."
source scripts/lib/cutover.sh # kc, is_primary
BASELINE_MIN=${BASELINE_MIN:-5} FAIL_MIN=${FAIL_MIN:-20} RECOVERY_MIN=${RECOVERY_MIN:-15} ZONAL_SHIFT_MIN=${ZONAL_SHIFT_MIN:-}
k() { kc eks --request-timeout=5s "$@"; }
tf() { terraform -chdir=terraform/aws/eks "$@"; }
# aws.exe on Windows can end its text output's lines with \r, which `read` and $(...) keep: the first run's ENI ids
# carried one, so the probers got no zone names and all wrote to one file. Strip it, keeping aws's exit status.
aws() { (set -o pipefail; command aws "$@" | tr -d '\r'); }
ts() { date -u +%H:%M:%S; }
event() { echo "$(ts) EVENT $*"; }
region=$(tf output -raw region)
export AWS_REGION=$region
vpc=$(tf output -raw vpc_id)
deny_nacl=$(tf output -raw zone_failure_nacl_id)
cluster_arn=$(tf output -raw cluster_arn)
default_nacl=$(aws ec2 describe-network-acls --filters "Name=vpc-id,Values=$vpc" "Name=default,Values=true" \
  --query 'NetworkAcls[0].NetworkAclId' --output text)

# Moves every subnet on the deny-all ACL back to the VPC's default ACL, and cancels this cluster's active zonal
# shifts. Safe to run any number of times.
restore() {
  local assoc shift_id
  for assoc in $(aws ec2 describe-network-acls --network-acl-ids "$deny_nacl" \
      --query 'NetworkAcls[0].Associations[].NetworkAclAssociationId' --output text); do
    aws ec2 replace-network-acl-association --association-id "$assoc" --network-acl-id "$default_nacl" >/dev/null &&
      event "subnet back on the default ACL $default_nacl (association $assoc)"
  done
  for shift_id in $(aws arc-zonal-shift list-zonal-shifts --resource-identifier "$cluster_arn" --status ACTIVE \
      --query 'items[].zonalShiftId' --output text 2>/dev/null); do
    aws arc-zonal-shift cancel-zonal-shift --zonal-shift-id "$shift_id" >/dev/null && event "zonal shift $shift_id cancelled"
  done
}

# zone_of <node>: its zone, from the label the cloud provider sets.
zone_of() { k get node "$1" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null; }

# Every pod with its node's zone: "zone namespace/pod node owner-kind phase".
placement() {
  awk 'NR == FNR { zone[$1] = $2; next } { print (($3 in zone) ? zone[$3] : "unscheduled"), $1 "/" $2, $3, $4, $5 }' \
    <(k get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}') \
    <(k get pods -A --no-headers -o custom-columns=NS:.metadata.namespace,P:.metadata.name,N:.spec.nodeName,O:.metadata.ownerReferences[0].kind,S:.status.phase) | sort
}

# What a zone would take with it, from placement's lines: every pod except DaemonSets' (each node runs its own) and
# finished Jobs'. Until 2026-12-12 this listed some namespaces only, and missed KEDA and cert-manager in run 1's zone.
# Marks the pods nothing replaces while their node is unreachable: a StatefulSet waits for the old pod to be confirmed
# gone (Prometheus, run 1), and a database instance for its volume. With group=1, a zone heading before each zone.
losses() {
  awk -v group="${1:-0}" '$4 != "DaemonSet" && $5 != "Succeeded" && $5 != "Failed" {
    if (group && $1 != last) { print "  " $1; last = $1 }
    note = ($4 == "StatefulSet") ? "   (StatefulSet: not replaced until the zone returns)" : \
           ($4 == "Cluster") ? "   (database instance: its volume stays in the zone)" : ""
    print "    " $2 note
  }'
}

plan() {
  echo "== Nodes"
  k get nodes -L topology.kubernetes.io/zone -L karpenter.sh/nodepool --no-headers |
    awk '{printf "  %-45s %-8s %s %s\n", $1, $2, $6, ($7 ? "karpenter" : "node group")}'
  echo "== What each zone would take with it (every pod but DaemonSets')"
  placement | losses 1
  echo "== The database"
  k -n storefront get cluster storefront-db -o jsonpath='  primary {.status.currentPrimary}, {.status.readyInstances}/{.status.instances} ready{"\n"}'
  k -n storefront get pvc -o custom-columns=PVC:.metadata.name,ZONE:.metadata.annotations.volume\\.kubernetes\\.io/selected-node --no-headers |
    while read -r pvc node; do echo "  $pvc on $node ($(zone_of "$node"))"; done
  echo "== The NAT gateway's zone (it's in a public subnet, which the experiment doesn't touch)"
  local nat_subnet
  nat_subnet=$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$vpc" "Name=state,Values=available" \
    --query 'NatGateways[0].SubnetId' --output text)
  aws ec2 describe-subnets --subnet-ids "$nat_subnet" --query 'Subnets[0].AvailabilityZone' --output text | sed 's/^/  /'
  if is_primary eks; then echo "== EKS's database is the primary: checkouts can run"
  else echo "== EKS's database is a replica: run bash scripts/db-switchover.sh eks first, or every checkout fails"; fi
}

case ${1:-} in
  plan) plan; exit 0 ;;
  restore) restore; exit 0 ;;
  *[0-9][a-z]) zone=$1 ;;
  *) echo "usage: eks-zone-failure.sh plan | restore | <zone, e.g. ${region}b>"; exit 1 ;;
esac

subnet=$(tf output -json private_subnets | python -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$zone")
[ -n "$subnet" ] || { echo "No private subnet in $zone: $(tf output -json private_subnets)"; exit 1; }
is_primary eks || { echo "EKS's database is a replica: checkouts would fail with or without a zone. Run bash scripts/db-switchover.sh eks first."; exit 1; }
[ "$(aws ec2 describe-network-acls --network-acl-ids "$deny_nacl" --query 'length(NetworkAcls[0].Associations)' --output text)" = 0 ] ||
  { echo "A subnet is already on the deny-all ACL (an earlier run?). Run: bash $0 restore"; exit 1; }
[ -z "$ZONAL_SHIFT_MIN" ] || [ "$ZONAL_SHIFT_MIN" -lt "$FAIL_MIN" ] || { echo "ZONAL_SHIFT_MIN must be under FAIL_MIN"; exit 1; }
az_id=$(aws ec2 describe-availability-zones --zone-names "$zone" --query 'AvailabilityZones[0].ZoneId' --output text)

out=${OUT:-eks-zone-failure-$zone-$(date -u +%m%d-%H%M)}
mkdir -p "$out"
# One prober per NLB address, named by its zone.
total_s=$(( (BASELINE_MIN + FAIL_MIN + RECOVERY_MIN + 10) * 60 ))
probers=() pids=()
for alloc in $(tf output -raw nlb_eip_allocation_ids | tr , ' '); do
  read -r ip eni < <(aws ec2 describe-addresses --allocation-ids "$alloc" \
    --query 'Addresses[0].[PublicIp,NetworkInterfaceId]' --output text)
  nlb_zone=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" \
    --query 'NetworkInterfaces[0].AvailabilityZone' --output text)
  BASE_URL=http://$ip DURATION_S=$total_s "${PYTHON:-python}" -u scripts/experiments/prober.py \
    > "$out/prober-$nlb_zone.log" 2>&1 &
  pids+=($!) probers+=("$nlb_zone")
  event "prober via $ip, the NLB's address in $nlb_zone"
done
shift_id=""
trap 'restore; kill "${pids[@]}" 2>/dev/null' EXIT
trap 'exit 130' INT TERM

placement > "$out/placement-before.txt"
event "zone $zone ($az_id), subnet $subnet; it holds:"
grep "^$zone " "$out/placement-before.txt" | losses

# The API's ready pods out of the replicas it should have. From the pods, which the control plane marks not ready
# when their node stops answering, not from the Rollout's status: in run 3 the Argo Rollouts controller was in the cut
# zone, and its status said 3/3 for 20 minutes with 2 pods working.
api_ready() {
  local ready
  ready=$(k -n storefront get pods -l app=storefront-api \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}') || return 1
  echo "$(grep -c True <<<"$ready")/$(k -n storefront get rollout storefront-api -o jsonpath='{.spec.replicas}')"
}
# The alerts firing in Prometheus, as name/severity, through the API server's service proxy; "-" when Prometheus
# doesn't answer (it may be in the cut zone). Watchdog and InfoInhibitor always fire, so they're left out.
firing() {
  k get --raw /api/v1/namespaces/monitoring/services/prometheus-operated:web/proxy/api/v1/alerts 2>/dev/null |
    python -c '
import json, sys
alerts = json.load(sys.stdin)["data"]["alerts"]
names = sorted({a["labels"]["alertname"] + "/" + a["labels"].get("severity", "-") for a in alerts
                if a["state"] == "firing" and a["labels"]["alertname"] not in ("Watchdog", "InfoInhibitor")})
print(",".join(names) or "none")' 2>/dev/null || echo -
}

# One state line: nodes by zone, Karpenter's node claims, API pods, the database, Pending pods, the alerts firing, how
# many Alertmanagers are ready to send them, and each prober's latest 10 s window. Events for the changes worth a
# timestamp: a node's Ready, a new node claim, the primary, the set of alerts firing.
declare -A seen_ready seen_claim
last_primary="" last_alerts=""
state() {
  local nodes claims api db primary pending alerts am p line name ready claim now_claims=" "
  nodes=$(k get nodes --no-headers -L topology.kubernetes.io/zone 2>/dev/null | awk '{printf "%s:%s ", substr($6, length($6)), $2}') || true
  # name zone Registered Initialized, one claim a line
  claims=$(k get nodeclaims -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.labels.topology\.kubernetes\.io/zone} {.status.conditions[?(@.type=="Registered")].status} {.status.conditions[?(@.type=="Initialized")].status}{"\n"}{end}' 2>/dev/null)
  api=$(api_ready 2>/dev/null)
  db=$(k -n storefront get cluster storefront-db -o jsonpath='{.status.currentPrimary} {.status.readyInstances}/{.status.instances}' 2>/dev/null)
  pending=$(k get pods -A --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l)
  alerts=$(firing)
  am=$(k -n monitoring get pods -l app.kubernetes.io/name=alertmanager \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c True)
  line="$(ts) STATE nodes ${nodes:-API unreachable}| claims $(echo "$claims" | grep -c .) | api ${api:--} | db ${db:--} | pending $pending"
  line+=" | alerts $alerts, $am alertmanager(s) ready"
  for p in "${probers[@]}"; do
    line+=" | $p $(grep window "$out/prober-$p.log" | tail -1 | cut -d' ' -f3-4)"
  done
  echo "$line"
  while read -r name ready; do
    [ -n "$name" ] || continue
    [ "${seen_ready[$name]:-}" = "$ready" ] || { [ -z "${seen_ready[$name]:-}" ] || event "node $name ($(zone_of "$name")) $ready"; seen_ready[$name]=$ready; }
  done < <(k get nodes --no-headers 2>/dev/null | awk '{print $1, $2}')
  while read -r claim; do
    [ -n "$claim" ] || continue
    name=${claim%% *}
    now_claims+="$name "
    [ "${seen_claim[$name]:-}" = "$claim" ] || { event "nodeclaim $claim (name zone registered initialized)"; seen_claim[$name]=$claim; }
  done <<< "$claims"
  for name in "${!seen_claim[@]}"; do
    [[ "$now_claims" == *" $name "* ]] || { event "nodeclaim $name gone"; unset "seen_claim[$name]"; }
  done
  if [ "$alerts" != "$last_alerts" ]; then
    event "alerts firing: $alerts"
    last_alerts=$alerts
  fi
  primary=${db%% *}
  if [ -n "$primary" ] && [ "$primary" != "$last_primary" ]; then
    [ -z "$last_primary" ] || event "database primary $last_primary -> $primary"
    last_primary=$primary
  fi
}
watch_for() { local end=$((SECONDS + $1 * 60)); while [ $SECONDS -lt $end ]; do state; sleep 30; done; }

watch_for "$BASELINE_MIN"
assoc=$(aws ec2 describe-network-acls --filters "Name=association.subnet-id,Values=$subnet" \
  --query "NetworkAcls[0].Associations[?SubnetId=='$subnet'].NetworkAclAssociationId | [0]" --output text)
aws ec2 replace-network-acl-association --association-id "$assoc" --network-acl-id "$deny_nacl" >/dev/null
event "FAIL: subnet $subnet ($zone) moved onto the deny-all ACL $deny_nacl"
if [ -n "$ZONAL_SHIFT_MIN" ]; then
  watch_for "$ZONAL_SHIFT_MIN"
  shift_id=$(aws arc-zonal-shift start-zonal-shift --resource-identifier "$cluster_arn" --away-from "$az_id" \
    --expires-in 2h --comment "eks-zone-failure.sh: $zone cut off" --query zonalShiftId --output text) &&
    event "zonal shift $shift_id away from $zone ($az_id)"
  watch_for "$((FAIL_MIN - ZONAL_SHIFT_MIN))"
else
  watch_for "$FAIL_MIN"
fi
placement > "$out/placement-during.txt"
k get events -A --sort-by=.lastTimestamp > "$out/events-during.txt" 2>&1
restore
event "RESTORE: $zone back on the default ACL"
until [ "$(k get nodes --no-headers 2>/dev/null | grep -c NotReady)" = 0 ]; do state; sleep 15; done
event "every node Ready"
watch_for "$RECOVERY_MIN"
placement > "$out/placement-after.txt"
k get nodeclaims -o wide > "$out/nodeclaims-after.txt" 2>&1
k -n kube-system logs -l app.kubernetes.io/name=karpenter --since=2h --tail=-1 --prefix > "$out/karpenter.log" 2>&1
k -n storefront get cluster storefront-db -o yaml > "$out/database-after.yaml" 2>&1

kill "${pids[@]}" 2>/dev/null
echo "--- probers (FAIL lines: first, last, count by error)"
for p in "${probers[@]}"; do
  f="$out/prober-$p.log"
  echo "via $p: $(grep -c FAIL "$f") failed requests, first $(grep FAIL "$f" | head -1 | cut -d' ' -f1)," \
    "last $(grep FAIL "$f" | tail -1 | cut -d' ' -f1), last total: $(grep window "$f" | tail -1 | cut -d'|' -f2)"
  grep FAIL "$f" | awk '{print "    " $3, $4, $6}' | sort | uniq -c | sort -rn | head -5
done
echo "Files in $out/: placement before, during and after; events; node claims; Karpenter's log; the database."
