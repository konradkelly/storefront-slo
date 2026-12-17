#!/bin/bash
# Slice 5's traffic ramp: moves the storefront's traffic from k3s to EKS through the weights of the two Route 53
# records on storefront-slo.click (terraform/aws/k3s/dns.tf, terraform/aws/eks/dns.tf), holding each step while it
# watches both clusters' SLO alerts. A page on either cluster sends all traffic back to k3s.
#   bash scripts/traffic-ramp.sh          # EKS 10% -> 50% -> 100%, HOLD_MINUTES (default 10) at each step
#   bash scripts/traffic-ramp.sh 50       # one step, no hold
#   bash scripts/traffic-ramp.sh 0        # everything back to k3s: the rollback
#
# Database first, then traffic (docs/eks.md, "The cutover"). The EKS app writes only to its own database, so EKS may
# get traffic only while that database is the primary: this refuses until `bash scripts/db-switchover.sh eks` has run.
# The rollback is the reverse: this with 0, then `bash scripts/db-switchover.sh k3s`, which refuses while EKS still
# has weight.
#
# The traffic: both load balancers admit only your IP and the load generator's, so it's k6 on one of them, through
# the name. DNS_TTL makes k6 resolve the name again every 10 s (its default is 5 minutes), and gives each session new
# connections, because a kept-alive connection never moves. For the cutover and its soak, the load generator
# (docs/eks.md, "The load generator"):
#   make load DURATION=30h
# or for a short run, on this machine:
#   MSYS_NO_PATHCONV=1 docker run --rm -e BASE_URL=http://storefront-slo.click -e DNS_TTL=10s -e DURATION=60m \
#     -v "$(cygpath -w "$PWD/loadtest"):/scripts:ro" grafana/k6:2.3.0 run /scripts/checkout.js
# Start it a few minutes before the ramp, so both clusters' SLIs have a baseline. The ramp prints the split DNS
# actually gave: with one client it's per lookup, not per request, so it wanders around the weight.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/cutover.sh # kc, is_primary, k3s_alias, dns_weight, dns_set_weights, dns_ttl

usage() { echo "usage: $0 [0-100]   (EKS's share of traffic; no argument: the whole ramp, 10 -> 50 -> 100)" >&2; exit 2; }
hold=$((${HOLD_MINUTES:-10} * 60))
case "${1:-}" in
  '') steps=(10 50 100) ;;
  *[!0-9]*) usage ;;
  *) [ "$((10#$1))" -le 100 ] || usage; steps=("$((10#$1))"); hold=0 ;;
esac
say() { echo "== $(date +%T) $*"; }

# Each cluster's Prometheus, through its Gateway at prometheus.<ip>.sslip.io (admits your IP only).
declare -A prom
for c in k3s eks; do
  prom[$c]=$(kc "$c" -n monitoring get httproute prometheus -o jsonpath='{.spec.hostnames[0]}') ||
    { echo "Can't reach the $c cluster (make up / make eks-up)" >&2; exit 1; }
done
# promq <cluster> <query> [label]: one line per series, "<label's value> <value>". Fails if Prometheus doesn't answer.
promq() {
  local out
  out=$(curl -sfG --max-time 10 "http://${prom[$1]}/api/v1/query" --data-urlencode "query=$2") || return 1
  python -c '
import json, sys
for r in json.load(sys.stdin)["data"]["result"]:
    print(r["metric"].get(sys.argv[1], "-"), r["value"][1])' "${3:-__name__}" <<<"$out"
}
# num <cluster> <query> [printf format] [scale]: one number, or "-" with no data. No traffic gives NaN, not 0
# (prometheus/rules/slo.yml), and an unreachable Prometheus gives "-" too: the alerts below are what decide.
num() {
  { promq "$1" "$2" || true; } |
    awk -v f="${3:-%.2f}" -v s="${4:-1}" 'NR==1 && $2 != "NaN" {printf f, $2 * s; found=1} END {if (!found) printf "-"}'
}
# The pages firing now: what would wake someone. Tickets are slow burns, for a person to look at, not a rollback.
pages() {
  local out
  out=$(promq "$1" 'ALERTS{alertstate="firing", severity="page", alertname=~"Storefront.*"}' alertname) ||
    { echo UNREACHABLE; return; }
  awk 'NF {print $1}' <<<"$out" | sort -u | paste -sd, -
}
rps() { num "$1" 'sum(rate(http_server_requests_seconds_count{application="storefront-api", uri!~"/actuator.*"}[2m]))' %.2f; }
status() {
  local c line="" r k3s_rps eks_rps
  for c in k3s eks; do
    r=$(rps "$c")
    [ "$c" = k3s ] && k3s_rps=$r || eks_rps=$r
    line+="$c: $r req/s, checkouts failed $(num "$c" slo:checkout_availability:error_ratio_rate5m %.1f%% 100)"
    line+=" slow $(num "$c" slo:checkout_latency:error_ratio_rate5m %.1f%% 100) | "
  done
  # What DNS actually did: with one client the split is per resolution, not per request.
  line+="on EKS: $(awk -v a="$k3s_rps" -v b="$eks_rps" 'BEGIN {if (a != "-" && b != "-" && a + b > 0) printf "%.0f%%", 100 * b / (a + b); else printf "-"}')"
  echo "   $(date +%T) $line"
}
budgets() {
  local c s
  for c in k3s eks; do
    printf '   %s budget left (28 d):' "$c"
    for s in checkout_availability checkout_latency catalog_availability cart_availability; do
      printf ' %s %s' "${s/_availability/}" "$(num "$c" "slo:${s}:error_budget_remaining" %.1f%% 100)"
    done
    echo
  done
}
set_eks_share() {
  say "DNS: EKS $1%, k3s $((100 - $1))%"
  dns_set_weights $((100 - $1)) "$1"
  echo "   every Route 53 server answers with it; resolvers and k6 catch up within $(dns_ttl) s"
}
rollback() {
  say "ROLLBACK: $1"
  set_eks_share 0
  sleep "$(($(dns_ttl) + 5))" # until no cached answer names EKS
  echo "All traffic is back on k3s, which writes to EKS's database over the peering. Look before switching the"
  echo "database back (bash scripts/db-switchover.sh k3s)."
  exit 1
}

say "Checking"
for c in k3s eks; do
  w=$(dns_weight "$c")
  [ "$w" != none ] || { echo "$c has no record on $DOMAIN_NAME: apply its stack first (make up / make eks-up)" >&2; exit 1; }
  echo "   $c: weight $w, Prometheus at ${prom[$c]}"
done
if [ "${steps[-1]}" -gt 0 ]; then
  is_primary eks || { echo "EKS's database isn't the primary: run bash scripts/db-switchover.sh eks first" >&2; exit 1; }
  [ "$(k3s_alias)" = storefront-db-eks.storefront.svc.cluster.local ] ||
    { echo "The k3s app doesn't write to EKS's database (storefront-db-primary): rerun db-switchover.sh eks" >&2; exit 1; }
  echo "   EKS's database is the primary, and the k3s app writes to it"
  for c in k3s eks; do
    p=$(pages "$c")
    [ "$p" != UNREACHABLE ] || { echo "$c's Prometheus (${prom[$c]}) doesn't answer" >&2; exit 1; }
    [ -z "$p" ] || { echo "$c is paging ($p): not moving traffic while the budget burns" >&2; exit 1; }
  done
  echo "   no pages on either cluster"
  # The nightly destroy would take both clusters mid-cutover. Nothing's lost (the next make eks-up restores EKS's
  # database as the primary, from its own archive), but the cutover would have to start again.
  if command -v gh >/dev/null && ! keep=$(gh variable get K3S_KEEP_UNTIL 2>/dev/null); then
    echo "   WARNING: K3S_KEEP_UNTIL isn't set, so tonight's 07:00 UTC destroy takes both clusters: make keep HOURS=30"
  elif [ -n "${keep:-}" ]; then
    echo "   the nightly destroy is held until $keep"
  fi
fi
budgets
status

trap 'echo; echo "Stopped by hand: DNS stays at EKS ${share:-?}%. Rollback: bash scripts/traffic-ramp.sh 0" >&2; exit 130' INT
for share in "${steps[@]}"; do
  set_eks_share "$share"
  [ "$hold" -gt 0 ] || break
  say "Holding $((hold / 60)) minutes at EKS $share%, checking both clusters every minute"
  end=$(($(date +%s) + hold))
  declare -A misses=([k3s]=0 [eks]=0)
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep 60
    status
    for c in k3s eks; do
      p=$(pages "$c")
      if [ "$p" = UNREACHABLE ]; then
        # One miss is a blip. Three in a row could be the cluster's Gateway, which the storefront goes through too.
        misses[$c]=$((misses[$c] + 1))
        echo "   $c's Prometheus didn't answer (${misses[$c]} in a row)"
        [ "${misses[$c]}" -lt 3 ] || rollback "$c's Prometheus didn't answer for 3 minutes"
        continue
      fi
      misses[$c]=0
      [ -z "$p" ] || rollback "$c is paging: $p"
    done
  done
done

say "Done: EKS $(dns_weight eks), k3s $(dns_weight k3s)"
budgets
if [ "${steps[-1]}" = 100 ]; then
  echo "All traffic is on EKS. Keep k3s for a day without burn-rate alerts before tearing it down (docs/ROADMAP.md)."
  echo "Rollback: bash scripts/traffic-ramp.sh 0, then bash scripts/db-switchover.sh k3s."
fi
