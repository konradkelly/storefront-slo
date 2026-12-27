#!/bin/bash
# Moves the database's primary role between k3s and EKS with CloudNativePG's planned switchover, then checks that no
# data was lost and that the old primary now follows the new one. Slice 3's rehearsal (docs/eks.md) runs it both ways:
#   bash scripts/db-switchover.sh eks    # k3s -> EKS
#   bash scripts/db-switchover.sh k3s    # EKS -> k3s, back to how git has it
# Needs both clusters up (make up, make eks-up) and their kubeconfigs in ~/.kube.
#
# How it works (k8s/overlays/k3s and k8s/overlays/eks have the topology):
#   1. let the new primary catch up first, so the write stop is short: switch WAL on the old one and wait until the
#      replica has replayed past that point from S3;
#   2. demote the old primary (its `replica.primary` names the other cluster). It stops writes, archives its last WAL
#      and writes a demotion token: its last position, timeline and system identifier;
#   3. wait until the replica has replayed up to the token's position and compare every row on both sides, while
#      nothing can write to either;
#   4. promote the new primary with that token. CloudNativePG replays up to the token's position first, so nothing
#      written before the demotion is lost. Without a token it would fail over instead, and the old primary would
#      have to be rebuilt;
#   5. take a base backup on the new timeline, and check the old primary replays it.
#
# `primary` and the token are overrides on each cluster's storefront Argo CD Application (spec.source.kustomize
# .patches), not git, because steps 2 and 3 must reach the two clusters in that order. The root app leaves that field
# alone (scripts/argocd-up.sh), so the override survives Argo CD and reruns of make up/eks-up, and the soak drill
# removes only its own patch from the list. Deleting the storefront Application would drop it.
#
# The k3s app follows the primary (slice 5): its storefront-db-primary alias is pointed at the new primary just before
# the demotion, over the VPC peering when that's EKS (scripts/peering-up.sh, checked first). The EKS app always uses
# its own database, so EKS should get traffic only while its database is the primary: switch to EKS before DNS moves
# any traffic there (scripts/traffic-ramp.sh checks), and move it all back to k3s before switching back (checked
# here: EKS's DNS weight must be 0). docs/eks.md, "The cutover".
set -euo pipefail
cd "$(dirname "$0")/.."

to=${1:-}
case "$to" in
  eks) from=k3s ;;
  k3s) from=eks ;;
  *) echo "usage: $0 eks|k3s   (the cluster whose database becomes the primary)" >&2; exit 2 ;;
esac
git_primary=k3s # what both overlays say
source scripts/lib/cutover.sh # kc, pod, sql, in_recovery, is_primary, k3s_alias, dns_weight
source scripts/lib/archive.sh  # record_primary
bucket="storefront-k3s-backups-$(aws sts get-caller-identity --query Account --output text | tr -d '\r')"

now() { date +%s; }
say() { echo "== $(date +%T) $*"; }
# wait_for <seconds> <description> <command...>: retries the command every 5 s
wait_for() {
  local limit=$1 what=$2 start
  shift 2
  start=$(now)
  until "$@" >/dev/null 2>&1; do
    [ $(($(now) - start)) -ge "$limit" ] && { echo "Gave up after ${limit}s waiting for $what" >&2; exit 1; }
    sleep 5
  done
  echo "   $what: $(($(now) - start))s"
}
replayed_past() { [ "$(sql "$1" "select pg_last_wal_replay_lsn() >= '$2'::pg_lsn")" = t ]; }
is_replica() { [ "$(in_recovery "$1")" = t ]; }
demotion_token() { kc "$1" -n storefront get cluster storefront-db -o jsonpath='{.status.demotionToken}'; }
has_token() { [ -n "$(demotion_token "$1")" ]; }
# The token is base64 JSON (CloudNativePG v1.30, pkg/utils/parser.go); this is its shutdown checkpoint's position.
token_redo() { base64 -d <<<"$1" | python -c 'import json, sys; print(json.load(sys.stdin)["latestCheckpointREDOLocation"])'; }
backup_phase() { kc "$1" -n storefront get backup "$2" -o jsonpath='{.status.phase}'; }
started_at() { sql "$1" 'select extract(epoch from pg_postmaster_start_time())::int'; }
restarted_since() { local t; t=$(started_at "$1") && [ "$t" -gt "$2" ]; }
timeline() { sql "$1" "select ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int"; }

# Every row of every table, hashed, so equal means the same data, not only the same counts.
fingerprint() {
  sql "$1" "select (select count(*) from orders) || ' orders, ' || (select count(*) from order_lines) || ' order lines, '
    || (select count(*) from cart_items) || ' cart items, ' || (select count(*) from product) || ' products; md5 '
    || (select md5(string_agg(x, '|' order by x)) from (
          select 'p' || t::text from product t union all select 'c' || t::text from cart_items t
          union all select 'o' || t::text from orders t union all select 'l' || t::text from order_lines t) s(x))"
}

# Both patches below send the resourceVersion they read, so neither overwrites a change made in between. Argo CD
# writes the Application's status every few seconds, though, so a patch can lose that race (409 Conflict, seen on
# 2026-11-28). Then read it again and retry; anything else is a real error.
err=$(mktemp)
trap 'rm -f "$err"' EXIT
retry_conflicts() {
  local i
  for i in 1 2 3 4 5 6; do
    "$@" && return 0
    grep -q Conflict "$err" || { cat "$err" >&2; return 1; }
    sleep 2
  done
  cat "$err" >&2
  return 1
}
override() { retry_conflicts override_once "$@"; }
point_k3s_app() { retry_conflicts point_k3s_app_once "$@"; }

# override <cluster> <primary> [token]: sets this tool's patch on the Cluster; none at all when it matches git.
override_once() {
  local c=$1 primary=$2 token=${3:-} body
  body=$(kc "$c" -n argocd get application storefront -o json | python -c '
import json, sys
app, primary, token, git_primary = json.load(sys.stdin), sys.argv[1], sys.argv[2], sys.argv[3]
patches = [p for p in (app["spec"]["source"].get("kustomize") or {}).get("patches") or []
           if p.get("target", {}).get("kind") != "Cluster"]
if primary != git_primary or token:
    ops = [{"op": "replace", "path": "/spec/replica/primary", "value": primary}]
    if token:
        ops.append({"op": "add", "path": "/spec/replica/promotionToken", "value": token})
    patches.append({"target": {"kind": "Cluster", "name": "storefront-db"}, "patch": json.dumps(ops)})
print(json.dumps({"metadata": {"resourceVersion": app["metadata"]["resourceVersion"]},
                  "spec": {"source": {"kustomize": {"patches": patches} if patches else None}}}))
' "$primary" "$token" "$git_primary")
  kc "$c" -n argocd patch application storefront --type merge -p "$body" >/dev/null 2>"$err"
}
spec_primary() { kc "$1" -n storefront get cluster storefront-db -o jsonpath='{.spec.replica.primary}'; }

# point_k3s_app <eks|k3s>: which database the k3s app's storefront-db-primary alias names (k8s/overlays/k3s/
# db-primary.yaml). Its own patch in the same list; "k3s" is what git says, so it just removes the patch.
point_k3s_app_once() {
  local target=$1 body
  body=$(kc k3s -n argocd get application storefront -o json | python -c '
import json, sys
app, target = json.load(sys.stdin), sys.argv[1]
patches = [p for p in (app["spec"]["source"].get("kustomize") or {}).get("patches") or []
           if p.get("target", {}).get("name") != "storefront-db-primary"]
if target == "eks":
    patches.append({"target": {"kind": "Service", "name": "storefront-db-primary"}, "patch": json.dumps(
        [{"op": "replace", "path": "/spec/externalName", "value": "storefront-db-eks.storefront.svc.cluster.local"}])})
print(json.dumps({"metadata": {"resourceVersion": app["metadata"]["resourceVersion"]},
                  "spec": {"source": {"kustomize": {"patches": patches} if patches else None}}}))
' "$target")
  kc k3s -n argocd patch application storefront --type merge -p "$body" >/dev/null 2>"$err"
}
k3s_alias_is() { [ "$(k3s_alias)" = "$1" ]; }
# Whether the k3s app can open a TCP connection to the EKS database's NLB, over the peering.
k3s_reaches_eks() {
  local p
  p=$(kc k3s -n storefront get pods -l app=storefront-api --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
  # Captured before grepping: curl's telnet:// exits non-zero even after it connects, which pipefail would report.
  local out
  out=$(kc k3s -n storefront exec "$p" -- curl -sv --max-time 5 telnet://storefront-db-eks:5432 </dev/null 2>&1) || true
  grep -q 'Connected to' <<<"$out"
}

say "Checking: $from is the primary, $to its replica"
for c in k3s eks; do
  kc "$c" -n storefront get cluster storefront-db >/dev/null || { echo "No database on $c" >&2; exit 1; }
done
is_primary "$from" || { echo "$from's database isn't the primary: nothing to switch from" >&2; exit 1; }
! is_primary "$to" || { echo "$to's database is already a primary" >&2; exit 1; }
[ "$(spec_primary "$to")" = "$from" ] || { echo "$to's Cluster doesn't name $from as the primary" >&2; exit 1; }
for c in "$from" "$to"; do
  echo "   $c: $(kc "$c" -n storefront get cluster storefront-db -o jsonpath='{.status.phase}'), primary pod $(pod "$c")"
done

if [ "$to" = eks ]; then
  # The k3s app keeps the traffic, and from the demotion on it can only write to EKS's database.
  k3s_reaches_eks || { echo "The k3s app can't reach the EKS database over the peering: run bash scripts/peering-up.sh" >&2; exit 1; }
  echo "   the k3s app reaches the EKS database over the peering"
else
  # From the demotion on, the EKS app's writes fail, so no traffic may reach it (scripts/traffic-ramp.sh 0 first).
  # "none": EKS has no DNS record at all.
  eks_weight=$(dns_weight eks)
  case "$eks_weight" in
    0|none) echo "   EKS gets no traffic (DNS weight $eks_weight)" ;;
    *) echo "EKS still has DNS weight $eks_weight: move its traffic first (bash scripts/traffic-ramp.sh 0)" >&2; exit 1 ;;
  esac
fi

say "Letting $to catch up before writes stop"
lsn=$(sql "$from" 'select pg_current_wal_lsn()')
sql "$from" 'select pg_switch_wal()' >/dev/null
wait_for 900 "$to replayed past $lsn from the archive" replayed_past "$to" "$lsn"

say "Pointing the k3s app at $to's database: writes start failing here"
# Before the demotion, not after: connections the app opens from here on go to $to, which takes writes once
# promoted. Any opened to $from before the alias changed (DNS caches) still write there until the demotion, which
# keeps everything they wrote, then closes them. One reopened to $from on a cached answer finds a replica, which
# refuses its writes: the app drops such a connection at its first refused write (db/EvictReadOnlyConnections).
# Before that fix, one pod kept ten of them for 30 minutes (2026-12-26).
stopped=$(now)
point_k3s_app "$to"
if [ "$to" = eks ]; then alias=storefront-db-eks.storefront.svc.cluster.local; else alias=storefront-db-rw.storefront.svc.cluster.local; fi
wait_for 120 "the k3s app's alias names $alias" k3s_alias_is "$alias"

say "Demoting $from"
override "$from" "$to"
wait_for 300 "$from's demotion token" has_token "$from"
token=$(demotion_token "$from")
# Postgres restarts as a replica after the shutdown checkpoint the token describes.
wait_for 300 "$from back up as a replica" is_replica "$from"
before=$(fingerprint "$from")
echo "   $from at demotion: $before"

say "Comparing with $to before promoting it"
# Compared while $to is still a read-only replica, so nothing can write in between. After promotion the app writes
# within seconds, and on 2026-12-12, with k6 running, 2 new cart items made this check fail on data that was fine.
# Every row $from wrote comes before the shutdown checkpoint in its token; CloudNativePG replays that far before it
# promotes anyway, so waiting for it here costs no extra time.
redo=$(token_redo "$token")
wait_for 900 "$to replayed past $from's last checkpoint ($redo)" replayed_past "$to" "$redo"
after=$(fingerprint "$to")
echo "   $to before promotion: $after"
if [ "$before" != "$after" ]; then
  echo "DATA DIFFERS between the demoted $from and $to after replaying everything $from wrote. Nothing was promoted:" >&2
  echo "both databases are replicas and writes are stopped. $from has every row; find the gap before promoting $to." >&2
  exit 1
fi
echo "   same data on both sides"

say "Promoting $to with the token"
override "$to" "$to" "$token"
wait_for 900 "$to promoted" is_primary "$to"
echo "   writes stopped for $(($(now) - stopped))s"
promoted_start=$(started_at "$to")
sql "$to" 'select txid_current()' >/dev/null && echo "   $to accepts writes"
# Outlives both clusters, so the next make eks-up restores the right database as the primary, and a new k3s doesn't
# start a second one (scripts/lib/archive.sh).
record_primary "$bucket" "$to"
echo "   recorded in s3://$bucket/primary"
# The token is only read at promotion. Keep `primary` (or nothing, when it's what git says).
override "$to" "$to"

say "Waiting for CloudNativePG to restart $to's new primary"
# It restarts it once after promotion (2026-11-25: 50 s after; 2026-11-28: about 40 s), and a backup requested
# before that fails with "the database system is shutting down". If no restart comes in 180 s, carry on.
t0=$(now)
until restarted_since "$to" "$promoted_start" 2>/dev/null; do
  [ $(($(now) - t0)) -ge 180 ] && { echo "   no restart in 180s"; break; }
  sleep 5
done
wait_for 300 "$to accepting connections" is_primary "$to"
echo "   $to is up as the primary"

say "A base backup on $to's new timeline"
# The archive's newest base backup is what a restore starts from (make up on k3s, make eks-up), and it should be on
# the timeline this database writes now.
backup="switchover-$(date -u +%Y%m%d%H%M%S)"
kc "$to" -n storefront create -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $backup
  namespace: storefront
spec:
  cluster:
    name: storefront-db
  target: primary
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
t0=$(now)
until [ "$(backup_phase "$to" "$backup" 2>/dev/null)" = completed ]; do
  if [ "$(backup_phase "$to" "$backup" 2>/dev/null)" = failed ]; then
    echo "Backup $backup failed: kubectl --context $to-storefront -n storefront describe backup $backup" >&2
    exit 1
  fi
  [ $(($(now) - t0)) -ge 900 ] && { echo "Gave up after 900s waiting for backup $backup" >&2; exit 1; }
  sleep 5
done

say "Checking $from now follows $to"
lsn=$(sql "$to" 'select pg_current_wal_lsn()')
sql "$to" 'select pg_switch_wal()' >/dev/null
wait_for 900 "$from replayed past $lsn from $to's archive" replayed_past "$from" "$lsn"
echo "   $to writes timeline $(timeline "$to")"

say "Done: $to's database is the primary, and $from's replays it"
if [ "$to" = eks ]; then
  echo "The k3s app writes to EKS's database over the peering. The EKS app may now get traffic:"
  echo "bash scripts/traffic-ramp.sh"
else
  echo "The k3s app writes to its own database again. The EKS app's writes fail: it should get no traffic."
fi
echo "Switch back: bash scripts/db-switchover.sh $from"
