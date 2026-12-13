# Postmortem: one EKS zone cut off under load, three runs (Phase 4b experiment)

| | |
|---|---|
| Date | 2026-12-06, 2026-12-11, 2026-12-12 |
| Authors | Konrad Kelly |
| Status | draft |
| Severity | unknown: the script didn't record alert states (see Detection) |
| SLOs affected | catalog-availability, cart-availability, checkout-availability |
| Duration | run 1: about 6 minutes of failures (04:58:41 to 05:04:31 UTC). Runs 2 and 3: 80 s and 70 s |
| Time to detect | not measured |
| Time to mitigate | no manual step in runs 1 and 2. Run 3 added a zonal shift at +3 minutes, after the failures had stopped |

The Phase 4b experiment ([ROADMAP](../ROADMAP.md#phase-4b-migrate-to-eks-later-sprint),
[eks.md](../eks.md#the-zone-failure-experiment)): `scripts/experiments/eks-zone-failure.sh` moves one zone's private
subnet onto a deny-all network ACL for 20 minutes while k6 sends traffic through `storefront-slo.click` (5 VUs, EKS at
weight 100), then restores it. Three probers on the laptop fetch through the NLB's three addresses, one each. Every
run cut the zone that held the database primary.

## Summary

Each run lost the database primary with its zone, and CloudNativePG promoted the replica within about 80 seconds
every time, with no data lost. In run 1 the failures went on for about 6 minutes, not 80 seconds: the only Envoy
Gateway controller was in the cut zone, so nothing told the Envoy proxies that the zone's API pod was gone, until
Kubernetes evicted the controller and started it again elsewhere. Running two controllers in different zones fixed
that: run 2 failed for 80 seconds. Run 2 also showed Karpenter launching its node into the zone that was cut off,
where it could never join, so two evicted pods stayed Pending for the whole outage. Run 3 started an ARC zonal shift
3 minutes into the cut to stop that. The shift made EKS cordon the zone's node and cancel the evictions, so nothing
was replaced at all, and the zone's single-replica pods, Alertmanager among them, stayed down for the full 20 minutes.

## Impact

| | Run 1 (us-east-1b) | Run 2 (us-east-1a) | Run 3 (us-east-1c, zonal shift at +3 min) |
|---|---|---|---|
| Failed prober requests | 76 of about 5,980 (the three probers' logs overwrote each other, so this is approximate) | 16 per prober, of about 6,380 | 14 per prober, of about 6,510 |
| Window of failures | 04:58:41 to 05:04:31 | 22:45:43 to 22:47:03 | 08:40:52 to 08:42:01 |
| Database failover | about 1 min 45 s | within 82 s | within 82 s |
| Pods replaced | yes, after the 5-minute eviction | two stayed Pending all 20 minutes | none: evictions cancelled |
| Karpenter | launched nothing; everything fit | launched a node in the cut zone, which never joined | launched nothing; nothing needed a node |

- **What clients saw:** timeouts (the probers wait 5 s) and some 503s, on reads as well as writes, because the API
  reads through the primary too. Every prober failed at the same moments, so the NLB address a client used made no
  difference. No run had an Envoy proxy in the cut zone, so losing one of the NLB's targets was never tested.
- **During run 1's 6 minutes** the probers got 0 to 10 answers per 30-second window instead of about 28. Most of each
  window went into requests that hung until they timed out, so throughput collapsed more than the error count shows.
- **Error budget, estimated from the probers:** run 1's 6 minutes are on the order of 15% of the 28-day catalog
  budget (99.9%, 40 minutes) and 3% of the checkout budget (99.5%, 3 h 22 m). Runs 2 and 3 cost about 3% of the
  catalog budget each. The SLIs themselves weren't read: Prometheus survived runs 2 and 3, and its remote-written
  copy (`cluster="eks-aws"`) is in Grafana Cloud.
- **Monitoring:** in run 1 Prometheus was in the cut zone and was never replaced (below), so the cluster measured
  nothing for 20 minutes. In run 3 Alertmanager was, so no alert could have been sent for 20 minutes.

## Timeline (UTC)

**Run 1, 2026-12-06, us-east-1b.** The zone held the database primary, the only Envoy Gateway controller, an API pod,
Prometheus and a CoreDNS replica.

| Time | Event |
|------|-------|
| 04:58:36 | **Trigger:** the zone's private subnet moved onto the deny-all ACL |
| 04:58:41 | First failed request |
| 04:59:32 | Node NotReady. API at 2 of 3 |
| 05:00:20 | CloudNativePG: "Current primary isn't healthy, initiating a failover". `storefront-db-2` (us-east-1a) is primary |
| 05:00:20 to 05:04:31 | Failures continue: the proxies still send a share of requests to 1b's API pod, which never answers |
| about 05:04:30 | Taint-based eviction, 5 minutes after NotReady. A new controller starts in us-east-1c, becomes leader and updates the proxies. The replacement API pod starts in us-east-1c |
| 05:04:31 | Last failed request |
| 05:19:18 | Subnet restored. Node Ready at 05:19:34 |
| 05:20:13 | Database 2 of 2: `storefront-db-1` rejoined as the replica |

**Run 2, 2026-12-11, us-east-1a**, after the fix (two controllers, commit 9260dc4). The zone held the primary, one of
the two controllers, an API pod and a CoreDNS replica.

| Time | Event |
|------|-------|
| 22:45:38 | **Trigger:** subnet cut off |
| 22:45:43 | First failed request |
| 22:47:00 | Node NotReady; `storefront-db-2` (us-east-1b) is primary |
| 22:47:03 | Last failed request |
| about 22:51:30 | Eviction. The replacement API pod and the replacement controller are Pending: "1 node(s) had untolerated taint(s), 2 Insufficient memory" |
| 22:51:34 | Karpenter launches a t3.medium for the two pods, **in us-east-1a** |
| 22:51 to 23:06 | The node can't join. Both pods wait, nominated to it. Two API pods and one controller carry the load without errors |
| 23:06:00 | Subnet restored |
| 23:06:48 | Both pods scheduled on the restored node. API 3 of 3, database 2 of 2 |
| 23:07:08 | Karpenter deletes its node claim, 15 minutes after launching it (its registration timeout) |

**Run 3, 2026-12-12, us-east-1c, with `ZONAL_SHIFT_MIN=3`.** The zone held the primary, one controller, an API pod,
CoreDNS, Alertmanager, kube-state-metrics, metrics-server and the Argo Rollouts controller.

| Time | Event |
|------|-------|
| 08:40:46 | **Trigger:** subnet cut off |
| 08:40:52 | First failed request |
| 08:42:01 | Last failed request |
| 08:42:08 | Node NotReady; `storefront-db-2` (us-east-1a) is primary |
| 08:43:58 | Zonal shift started. Karpenter: "Zonal shift detected: offerings in zone us-east-1c (use1-az4) are unavailable" |
| 08:44:46 | EKS cordons the node. Kubernetes cancels the pending evictions of all 14 of its pods ("Cancelling deletion of Pod") |
| 08:44 to 09:01 | Nothing is evicted or replaced. The zone's pods stay on the unreachable node |
| 09:01:15 | Subnet restored; the script cancels the shift at 09:01:18 |
| 09:01:52 | Database 2 of 2 |
| 09:01:55 | Node uncordoned, 37 s after the shift was cancelled |

## Detection

Not measured, and that is the first gap. The script logs nodes, node claims, the database and the probers, but not
alert states, and nobody watched Slack during the runs. What can be said:
- Run 1 had no Prometheus for the whole cut: the cluster could not have alerted on the outage it was having.
- Run 3 had no Alertmanager for the whole cut: Prometheus could evaluate alerts, but nothing could deliver them.
- A page was possible in every run. The catalog fast-burn page needs an error ratio over 1.44% (14.4 times the
  budget rate) in both the last 5 minutes and the last hour, and 80 s of failures is about 2% of an hour. Whether it
  fired depends on what the API's own counters recorded, and requests that hang may never reach them: in the k3s
  node stops, the SLIs recorded a small share of what the probers saw.
- `StorefrontProbeFailing` needs most probes failing over 3 minutes, held for 2 more. Only run 1 lasted long enough.

## Root cause and trigger

**Trigger:** a zone's private subnet cut off by a network ACL. Its nodes keep running but can't reach the control
plane, the other zones or the NAT gateway, and nothing can reach them.

**Root causes and contributing factors:**

1. **Run 1: one Envoy Gateway controller.** The proxies get their routes and endpoints from the controller over xDS.
   With the controller unreachable, they kept the last endpoint list, which still had 1b's API pod in it, until the
   controller was evicted and started again 5 minutes later. Kubernetes had marked the pod not ready within a minute;
   nobody could tell the proxies. In Envoy Gateway v1.9.2 every controller replica serves xDS, not only the leader
   (`internal/provider/kubernetes/kubernetes.go` sets `NeedLeaderElection: false` for the controllers), and a proxy
   drops a silent controller after its HTTP/2 keepalive (30 s interval, 5 s timeout, `bootstrap.yaml.tpl`). Two
   replicas in different zones are enough, and run 2 confirmed it.
2. **About 80 seconds is the floor with one primary.** In every run the failures stopped when the replica was
   promoted. The promotion waits for Kubernetes to mark the node NotReady, which took 70-80 s after the cut. Requests
   until then hang on connections to a primary that never answers.
3. **Run 2: Karpenter sent its node to the failed zone.** The API's zone spread is `DoNotSchedule` with
   `nodeTaintsPolicy: Honor` (Phase 2.2), and so is the new controller spread. The scheduler leaves the failed zone's
   tainted node out of the spread, but Karpenter's simulation appears not to: with one API pod each in 1b and 1c,
   only 1a kept the skew at 1, so that's where it launched. The remaining nodes had no memory for the two pods, which
   in run 1 still fit: the second controller now takes 256Mi on one of them.
4. **Run 3: a zonal shift cancels evictions.** The EKS docs say it directly: during a shift "all the nodes in the
   impacted AZ are cordoned" and "Pods are not evicted from the nodes". That's right for a zone that is degraded but
   still running. For a zone that is gone, it keeps every single-replica pod there down until the shift ends.
5. **StatefulSet pods on an unreachable node are never replaced.** A StatefulSet won't start a pod's replacement
   until the old pod is confirmed gone, and an unreachable kubelet can't confirm it. Prometheus (run 1) and
   argocd-application-controller stayed down all 20 minutes even though both keep their data in an emptyDir and
   could have started anywhere. Only the database instances are tied to their zone by an EBS volume.

## Resolution

Restoring the subnet ended each run. Within about a minute the node was Ready, the old primary rejoined as a replica
(both instances ready), and Pending pods scheduled. Run 1 led to the fix in commit 9260dc4: two Envoy Gateway
controllers with a zone spread and a PDB of 1 (`k8s/platform/values-eks.yaml`).

## What went well

- Automatic database failover every time, within 80-105 s, with no data lost: the old primary rejoined as a replica
  on its own volume.
- After the fix, failures stopped as soon as the database failed over. Two API pods and one controller carried the
  load for 20 minutes with no errors.
- The NLB's cross-zone balancing made the three addresses behave the same.
- Restores were quick and clean, and the nightly destroy removed both clusters cleanly after runs 1 and 2.

## What went poorly

- Run 1's 6-minute outage, from a single controller replica.
- Run 2's replacements never ran, and Karpenter spent 15 minutes on a node that couldn't join.
- Run 3's zonal shift, the step meant to help, stopped all self-healing.
- Run 1's prober data was spoiled: `aws.exe` ended the ENI ids with a carriage return, the zone lookup failed, and
  all three probers wrote to one file. Fixed in 9260dc4 (an `aws()` wrapper strips it).
- The state line's API column reads the Argo Rollout's status. In run 3 the Rollouts controller was in the cut zone,
  so it showed 3 of 3 the whole time, against 2 working pods.
- `plan` lists only some namespaces. It missed KEDA's webhook and cert-manager, which were in run 1's zone.
- Run 3's switchover to EKS stopped at its data check: k6 was already running, the k3s app wrote 2 cart items into
  EKS's database in the seconds after promotion, and the check can't tell new rows from lost ones. The skipped
  steps were finished by hand.

## Where we got lucky

- **No run cut a zone with an Envoy proxy.** The proxies were in the other two zones every time, so the NLB never had
  to drop a target, and the expected burst of failures while its health checks catch up is still unmeasured.
- **The NAT gateway survived.** It's in a public subnet, which the experiment doesn't cut. A real outage of its zone
  takes away every node's outbound traffic: image pulls not served from S3, Grafana Cloud's remote write, AWS APIs
  outside the VPC endpoints.
- **Prometheus survived runs 2 and 3, and Alertmanager runs 1 and 2,** only because of where they happened to be.

## Action items

| Action | Type | Owner | Tracking |
|--------|------|-------|----------|
| Two Envoy Gateway controllers, zone spread, PDB of 1 | prevent | | done, 9260dc4 |
| Probers named by zone: strip `aws.exe`'s carriage returns | process | | done, 9260dc4 |
| Alertmanager: 2 replicas across zones, with a PDB (also an item from the [k3s control-plane stop](2026-10-29-k3s-control-plane-stop.md)). EKS only, `k8s/monitoring/kps-values-eks.yaml` | detect | | branch feat/eks-zone-followups |
| Prometheus: kept at one, and documented in `kps-values-eks.yaml`. A second doubles its memory and what Grafana Cloud receives, and needs deduplicating. The runbook below lets it restart elsewhere | detect | | branch feat/eks-zone-followups |
| Room for evicted pods when a zone is gone: placeholder pods holding 768Mi per zone at a priority below every real pod (`k8s/cluster/eks/capacity-reserve.yaml`). `ScheduleAnyway` was rejected: Karpenter treats a preference as required while it can be met, and to Karpenter a node in the failed zone looks launchable. Not yet tested on AWS | prevent | | branch feat/eks-zone-followups |
| Runbook [ZoneOutage](../runbooks/ZoneOutage.md): a zonal shift for a degraded zone; for a zone that is gone, the shift, stopping its nodes, and the `node.kubernetes.io/out-of-service` taint, which releases StatefulSet pods. Not yet tested | mitigate | | branch feat/eks-zone-followups |
| `eks-zone-failure.sh`: record alert states and ready Alertmanagers; read the API's ready pods, not the Rollout's status; `plan` lists every pod but DaemonSets' and marks those that stay with their zone | detect | | branch feat/eks-zone-followups |
| `db-switchover.sh`: compare the data before promotion, once the replica has replayed to the demotion token's checkpoint, so writes after promotion can't look like lost rows | process | | branch feat/eks-zone-followups |
| Run once more with an Envoy proxy in the cut zone, to measure the NLB dropping a target | process | | |
