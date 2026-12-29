# Cutover review: the storefront moves from k3s to EKS (Phase 4b)

| | |
|---|---|
| Date | 2026-12-15, with the soak until 2026-12-16 (UTC) |
| Authors | Konrad Kelly |
| Status | draft |
| Severity | none: no alert fired. With the SLO blind spot fixed, the switchover would have paged (see Detection) |
| SLOs affected | cart-availability |
| Duration | writes were refused for at least 20 s (04:14:55 to 04:15:15 UTC) |
| Time to detect | about 41 hours: found by hand on 2026-12-16 |
| Time to mitigate | none needed; the switchover ended it |

The planned move of Phase 4b ([ROADMAP](../ROADMAP.md#phase-4b-migrate-to-eks-later-sprint),
[eks.md](../eks.md#the-cutover-slice-5)): the database first, then the traffic, then a day on EKS. k6 ran on its own EC2
instance for 30 hours throughout, sending about 4 requests a second to `storefront-slo.click`.

## Summary

The cutover worked. The database moved to EKS with no data lost, traffic followed in three steps over 22 minutes, and
EKS then served all of it for 29.5 hours with no server errors, restarts or alerts. Three shoppers failed to add an item
to their cart during the database switchover. That was the whole cost: 3 failed requests out of about 443,000.

The SLOs missed those three. The cart's budget read 100% afterwards, because `rate()` can't see errors that arrive
with a new series. They were found by reading the raw counters almost two days later.

EKS is ready to be the storefront's home. When this was written, k3s couldn't be removed yet, because every new EKS
database was restored from k3s's archive. That was fixed and checked on 2026-12-20 ([below](#can-k3s-go)).

## Impact

| | k3s | EKS | Both |
|---|---|---|---|
| Shopper requests, without the synthetic probe | about 5,800 | about 437,500 | about 443,000 |
| Server errors (5xx) | 3 | 0 | 3 |
| Orders paid | 56 | 4,669 | 4,725 |
| Orders that failed on payment | 0 | 2 | 2 |

- **What shoppers saw:** three "add to cart" requests failed with a 500, all within 0.2 seconds. About a minute later
  the new primary restarted, and a few requests waited up to 1.5 seconds. None of those failed.
- **The client agrees.** k6 also counted exactly 3 failed requests, so nothing was lost in front of the clusters, where
  their own metrics can't see.
- **The two failed payments** are the app's simulated ones (`PAYMENT_FAILURE_RATE`, 0.1%), not the cutover's doing.
- **No data lost.** The switchover compares both databases before promoting. On 2026-12-16 both still held the same
  19,353 orders, with the same hash. Order ids jump from 14798 to 14826 at the switchover. Those aren't lost orders:
  Postgres reserves sequence values ahead, and a new primary skips the unused ones.

### Budget spent

| SLO | What the dashboards said | What was really spent, over the run's traffic | The same errors, over 28 days of this traffic |
|---|---|---|---|
| Cart availability (99.9%) | 0% | **10.6%** (3 of 28,423 requests) | 0.5% |
| Checkout availability (99.5%) | 8.6% on EKS | 8.5% (2 of 4,727), all simulated payment failures | 0.4% |
| Catalog availability (99.9%) | 0% | 0% | 0% |
| Checkout latency (99% under 500 ms) | 0% | 0%; p99 was about 0.25 s on EKS, the slowest 0.44 s | 0% |

The clusters were new, so their "28-day" budgets cover only this run, which makes a few errors look large. The last
column scales them to a full window.

**The cutover itself spent 3 requests of the cart's budget, and nothing else.**

## Timeline (UTC)

| Time | Event |
|------|-------|
| 12-15 04:12:57 | k6 starts its 30 hours. All traffic is on k3s |
| 04:14:42 | Last order before the switchover |
| ~04:14:52 | k3s's database is demoted. Its app has already been pointed at EKS's database, which is still a read-only replica |
| 04:14:55 | **The three failures:** `POST /cart/items`, "cannot execute INSERT in a read-only transaction" |
| 04:15:15 | EKS's database is promoted (timeline 37) and takes writes |
| 04:15:37 | First order after the switchover, from the k3s app to EKS's database over the peering |
| 04:15:59 | CloudNativePG restarts the new primary, as it does after every promotion. Open sessions get 15 s to finish |
| 04:16:14 | The remaining sessions are cut. Postgres is back at 04:16:16 |
| 04:20:10 | Ramp: EKS gets DNS weight 10 |
| 04:31:18 | Ramp: weight 50 |
| 04:42:25 | Ramp: weight 100. k3s served its last shopper within about two minutes |
| 12-16 10:13:07 | k6 finishes. 29.5 hours on EKS alone |

Traffic by step, without the probe:

| Weight to EKS | Shopper requests on EKS | Share |
|---|---|---|
| 10% | 49 of 2,750 | 1.8% |
| 50% | 1,396 of 2,655 | 52.6% |
| 100%, first 2 minutes | 417 of 510 | 82% |
| 100%, after that | all | 100% |

![Requests per second, stacked by cluster: EKS's share is a small bump during the 10% step, swings during the 50% step, and
is nearly everything from 20:45](img/2026-12-14-cutover-traffic-by-cluster.png)

*The ramp, in Pacific time (UTC-8): weight 10 at 20:20, 50 at 20:31, 100 at 20:42. The total stays near 4 requests a second.
The sliver left on k3s at the end is the synthetic probe. The three failures came before this chart starts.*

### The soak

29 hours of the soak on EKS alone, from 12-14 21:00 to 12-16 02:10 Pacific:

![Checkout p99 between 0.23 and 0.38 seconds, under a line at 0.5](img/2026-12-16-eks-soak-checkout-p99.png)

*Checkout p99 in seconds (green) against the 500 ms limit (yellow), over 30-minute windows. The axis starts at 0.2. Each
window holds only about 80 checkouts, so one slow checkout lifts the line until it leaves the window.*

![CPU use of four nodes: mostly between 4% and 15%, with short spikes up to 34%](img/2026-12-16-eks-soak-node-cpu.png)

*CPU use by node, as a fraction. The cause of the yellow node's spikes wasn't looked into.*

![Memory use of four nodes: three flat at about 21%, 54% and 56%, one rising from 70% to about 76% and levelling
off](img/2026-12-16-eks-soak-node-memory.png)

*Memory use by node, as a fraction, with the same colors. The axis starts just below 0.2.*

## Detection

Nothing detected the three failures. Two gaps lined up:

- **The SLOs couldn't see them.** The app created a route's 500 counter at its first 500, already at 1, and `rate()`
  only sees a rise between two samples. The ROADMAP had noted this blind spot in Phase 2 and left it open.
- **k6's side had no alert yet.** The one written since (PR #4) fires above 5% failures over 5 minutes. Three failures in
  about 1,200 requests wouldn't have set it off either, and shouldn't.

**With the fix (PR #6), the same switchover would page.** The load had been running for 2 minutes, so 3 errors in
23 cart requests is a burn rate of about 130, against a threshold of 14.4. That's calculated, not observed. The alert
isn't wrong, but the sample is tiny. With more traffic behind it, the same 3 errors weigh less:

| Load running before the switchover | The same 3 errors |
|---|---|
| under about 30 minutes | page |
| 30 minutes to 3 hours | ticket |
| over about 3 hours | nothing |

## Root cause

- **The failed writes are by design.** `db-switchover.sh` points the app at the new database first, then demotes the old
  one, compares the two, and only then promotes the new one. In between, both are read-only and every write is refused.
  That pause is what lets it prove that no data was lost.
- **Nothing retried them.** A write refused as read-only goes straight back to the shopper as an error, though the same
  write would have worked 20 seconds later.

## What went well

- **The order held:** database first, then traffic. Orders from k3s's app went to EKS's database until the ramp ended.
- **We now know what a switchover costs shoppers:** 3 failures, in at least 20 seconds of refused writes. Earlier ones
  stopped writes for 29 to 46 seconds by the script's own, wider measure, but nobody had counted failed requests.
- **EKS was steady.** The API stayed at 3 pods and the cluster at 4 nodes. No node went over 35% of
  its CPU. One node briefly reached 82% of its memory, and otherwise stayed at or under about 80%
  ([charts](#the-soak)).
- **The load generator** ran for 30 hours without a laptop, and its count settled what the clusters couldn't.
- **k3s stayed a true fallback.** It replayed everything EKS wrote, and kept archiving it too.

## What went poorly

- **The SLOs reported a clean cutover that wasn't quite clean.**
- **The 10% step tested almost nothing.** EKS got 1.8% of the traffic and not one checkout. One client behind one
  resolver moves in bursts, so 11 minutes was too short to count on reaching 10%. The ramp moved to 50% on "no alerts",
  which on EKS meant "nothing to alert on".
- **The database's volumes were too small.** They sat at 62% of 1 GiB, nearly all of it write-ahead log, which Postgres
  may grow to about 1 GB. A burst of writes could have filled them and stopped the database.

## Where we got lucky

- **Traffic was light.** About 13 cart writes and checkouts a minute meant only 3 landed badly. Ten times the traffic
  would mean roughly ten times the failures.
- **The disks never filled**, because the soak browsed far more than it bought.

## Can k3s go?

**Update, 2026-12-20: yes.** `eks-up.sh` now restores from EKS's own archive once EKS is the primary (PR #8). With no k3s
cluster up, EKS came back with all 19,353 orders and served 45 minutes of heavy checkouts without a server error
([eks.md](../eks.md#eks-on-its-own)). What follows is the position on 2026-12-16.

The ROADMAP's condition, a full day on EKS without burn-rate alerts, is met. **But k3s can't be removed yet:**

- **EKS depends on k3s's archive.** `make eks-up` always restores the newest backup under `storefront-db/`, which is
  k3s's. It never restores EKS's own archive under `eks/`. Without a k3s cluster keeping that archive current, each new
  EKS cluster would start from older and older data.
- **Until then, the two can be torn down together safely.** eks.md said that k3s's next restore would miss everything
  EKS wrote. It doesn't: as a replica, k3s archived EKS's writes as well. On 2026-12-16 both archives ended at the same
  segment, so a teardown should cost at most the last few minutes of writes.

**Recommendation:** teach `eks-up.sh` to restore from EKS's own archive, then stop running k3s, but keep its Terraform
as the documented alternative. Running both, plus the load generator, costs about $14.60 a day at list prices. EKS
alone costs about $8.50, plus $1 for each node Karpenter adds (one, during this run).

## Action items

| Action | Type | Owner | Tracking |
|--------|------|-------|----------|
| Count a route's first errors: register each route's 500 series at startup | detect | | PR #6 |
| Alert on the load generator's failures, which no cluster can see | detect | | PR #4 |
| 5 GiB for each of EKS's Postgres volumes | prevent | | PR #6 |
| Heavy checkouts for 30-60 minutes: the disk stays well below full | detect | | done 2026-12-20: 8% after 45 minutes ([eks.md](../eks.md#eks-on-its-own)) |
| A switchover under load, on an image with the PR #6 fix: any 500s show in the budget | detect | | done 2026-12-26: they do ([postmortem](2026-12-26-switchover-under-load.md)) |
| Run the load for at least 30 minutes before a switchover, or expect a page | process | | open |
| Make each ramp step wait until EKS has served a minimum number of checkouts, not only a number of minutes | process | | open |
| Let `eks-up.sh` restore from EKS's own archive | process | | PR #8, checked on AWS 2026-12-20 |
| Decide whether the app should retry a write refused as read-only | mitigate | | open |

## Where the numbers come from

Both clusters' Prometheus, read on 2026-12-16 while both clusters were still up; the app's and Postgres's logs; the `orders`
table; CloudTrail, for the DNS changes; and k6's counter in Grafana Cloud. The charts are from Grafana Cloud, taken on 2026-12-29, and include the probe. In the
request counts, its share (one request every 15 s per cluster) is subtracted, so those are approximate. Costs are the docs'
list prices, not the bill.
