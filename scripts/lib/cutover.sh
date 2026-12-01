#!/bin/bash
# What the cutover's two scripts share (slice 5, docs/eks.md "The cutover"): scripts/db-switchover.sh moves the
# database, scripts/traffic-ramp.sh moves traffic, and each checks the other's half first. Sourced from the repo root,
# not run. Needs both kubeconfigs in ~/.kube (make up, make eks-up) and the AWS CLI logged in.

# kc <k3s|eks> <kubectl args...>: that cluster's own kubeconfig and context, never your default one.
kc() {
  local c=$1 f="$HOME/.kube/storefront-$1.yaml"
  shift
  command -v cygpath >/dev/null && f=$(cygpath -w "$f")
  MSYS_NO_PATHCONV=1 kubectl --kubeconfig "$f" --context "$c-storefront" "$@"
}
pod() { kc "$1" -n storefront get cluster storefront-db -o jsonpath='{.status.currentPrimary}'; }
sql() { kc "$1" -n storefront exec "$(pod "$1")" -c postgres -- psql -d storefront -AtXq -c "$2"; }
in_recovery() { sql "$1" 'select pg_is_in_recovery()'; }
is_primary() { [ "$(in_recovery "$1")" = f ]; }
k3s_alias() { kc k3s -n storefront get service storefront-db-primary -o jsonpath='{.spec.externalName}'; }

# Windows Python and the AWS CLI don't know Git Bash's /tmp paths.
native() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

# The storefront's name: one weighted A record per cluster (terraform/aws/{k3s,eks}/dns.tf).
DOMAIN_NAME=${DOMAIN_NAME:-storefront-slo.click}
zone_id() {
  [ -n "${_zone_id:-}" ] || _zone_id=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN_NAME" \
    --query "HostedZones[?Name=='$DOMAIN_NAME.' && Config.PrivateZone==\`false\`].Id | [0]" --output text |
    tr -d '\r' | sed 's#.*/##')
  [ -n "$_zone_id" ] && [ "$_zone_id" != None ] || { echo "No public Route 53 zone for $DOMAIN_NAME" >&2; return 1; }
  echo "$_zone_id"
}
dns_records() { # the name's weighted A records, as JSON
  aws route53 list-resource-record-sets --hosted-zone-id "$(zone_id)" --start-record-name "$DOMAIN_NAME" \
    --start-record-type A --output json \
    --query "ResourceRecordSets[?Name=='$DOMAIN_NAME.' && Type=='A' && SetIdentifier]"
}
# dns_weight <k3s|eks>: its record's weight, or "none" when that stack has no record (it's down).
dns_weight() {
  dns_records | python -c '
import json, sys
w = [r["Weight"] for r in json.load(sys.stdin) if r["SetIdentifier"] == sys.argv[1]]
print(w[0] if w else "none")' "$1"
}
# dns_set_weights <k3s weight> <eks weight>: both in one change, so no answer ever comes from a half-made change.
# Waits until every Route 53 server has it. A missing record may only be asked for 0.
dns_set_weights() {
  local batch change
  batch=$(mktemp)
  dns_records | python -c '
import json, sys
want = {"k3s": int(sys.argv[1]), "eks": int(sys.argv[2])}
records = {r["SetIdentifier"]: r for r in json.load(sys.stdin)}
changes = []
for name, weight in want.items():
    if name not in records:
        if weight:
            sys.exit(f"{name} has no DNS record (is it up?), so it cannot get weight {weight}")
        continue
    r = dict(records[name], Weight=weight)
    changes.append({"Action": "UPSERT", "ResourceRecordSet": r})
print(json.dumps({"Comment": "traffic-ramp: k3s %(k3s)d, eks %(eks)d" % want, "Changes": changes}))
' "$1" "$2" >"$batch" || { rm -f "$batch"; return 1; }
  change=$(aws route53 change-resource-record-sets --hosted-zone-id "$(zone_id)" \
    --change-batch "file://$(native "$batch")" --query ChangeInfo.Id --output text | tr -d '\r')
  rm -f "$batch"
  MSYS_NO_PATHCONV=1 aws route53 wait resource-record-sets-changed --id "$change"
}
dns_ttl() { dns_records | python -c 'import json, sys; print(max([r["TTL"] for r in json.load(sys.stdin)] or [0]))'; }
