# Postmortem: the database switchover under load, and one pod left writing to a replica

| | |
|---|---|
| Date | 2026-12-26 (times are Pacific, UTC-8) |
| Authors | Konrad Kelly |
| Status | draft |
| Severity | page: the cart's availability budget, as the test intended |
| SLOs affected | cart-availability, checkout-availability |
| Duration | writes refused for 50 s (16:33:15 to about 16:34:05). One pod's writes then failed until 17:02:56 |
| Time to detect | the budget alerts were firing by 16:50. The stuck pod was found by hand at 16:51 |
| Time to mitigate | none: the pod recovered by itself after 29.5 minutes |

A planned test from the cutover review's action items ([review](2026-12-15-eks-cutover.md#action-items)): move the
database from k3s to EKS while k6 sends traffic, and check that the failed requests now show in the error budget. On
2026-12-15 three 500s at the switchover left the cart's budget at 100%. The fix (PR #6) registers every route's 500
series at 0 when the app starts, and was first released on 2026-12-20.

Setup: the primary record set back to `k3s` by hand, then `make loadgen-up`, `make up`, `make eks-up`, `make
peering-up`. k3s restored its own archive (19,353 orders); EKS ran as its replica. k6 ran the `browse` profile with
20 VUs from 15:48, all on k3s, and `bash scripts/db-switchover.sh eks` ran at 16:32, after 44 minutes of load.

## Summary

The fix works. Prometheus counted the cart's 500s exactly (245 on the raw counter, 246 by `increase()`), the cart's
budget went from full to below zero, and its page fired. The switchover itself was clean: writes refused for 50 s, the
same 19,805 orders on both sides, and EKS the primary on timeline 39.

But 417 cart requests failed, not the 14 or so expected. About 15 came from the 50 seconds. The other 402 came from one
API pod, `h96pm`, which kept all ten of its database connections on k3s's database after it had become a read-only
replica. Every write on them failed for 29.5 minutes, until the connection pool replaced them at their maximum age.
PR #12 makes the pool drop such a connection at its first refused write.

## Impact

| | Count |
|---|---|
| Failed cart requests | 417: 15 in the 50-second window (7 and 8 on two pods), 402 from `h96pm` |
| Failed checkouts (500) | 8 by 16:50 |
| Orders | 19,805 identical on both sides at the switchover; 19,916 on EKS by 16:50 |
| Cart budget, as Prometheus read it at 16:50 | -61. This Prometheus had an hour of history, so the failures were weighed against an hour of traffic |
| Checkout budget at 16:50 | -1.5 |

The two other pods' failures stopped by about 16:34, when EKS was promoted.

## Timeline

| Time | Event |
|------|-------|
| 15:48:14 | k6 starts: 20 VUs, `browse`, 75 minutes. All traffic on k3s |
| 16:11 | Before reading: 0 cart 500s on the raw counter and in `increase()`, budget 1. Six cart 500 series wait at 0, two routes on each of 3 pods |
| 16:32:33 | `db-switchover.sh eks` checks both databases and the peering |
| 16:32:57 | EKS catches up from the archive (14 s) |
| 16:33:15 | The k3s app's database name is pointed at EKS, still a read-only replica. **Writes start failing** |
| 16:33:24 | k3s is demoted. Its restart cuts every connection |
| 16:33:28 | `h96pm` reconnects, on a cached DNS answer: all ten connections go to k3s |
| 16:33:37 | k3s is back as a replica. EKS replays up to k3s's last checkpoint (4 s): 19,805 orders on both sides, same hash |
| 16:33:47 | EKS is promoted with the demotion token (14 s). **Writes work again at about 16:34:05**, except on `h96pm` |
| 16:34:20 | CloudNativePG restarts EKS's new primary, as after every promotion |
| 16:35:09 | A base backup on timeline 39 |
| 16:35:56 | k3s follows EKS. The switchover is done |
| 16:50 | After reading: 245 cart 500s raw, 246 counted, cart budget -61. Cart page and ticket, checkout ticket firing |
| 16:51 | `h96pm` found: its 10 connections are on k3s's replica, opened at 16:33:28-29 |
| 17:02:56 | `h96pm`'s last failed write. Its writes succeed from then on |
| 17:03:14 | k6 ends |

## Detection

- **The SLOs saw every failure**, which is what the test was for. Without the fix, the first failure on each of the
  six cart series would have been invisible, and in a run like 2026-12-15's, all of them.
- **Nothing pointed at the pod.** The alerts said the cart was failing, not that one pod was. It took the per-pod
  counters and `pg_stat_activity` on k3s's database to find it.

## Root cause

1. `db-switchover.sh` points the app's database name at the new primary, then demotes the old one, whose restart closes
   every connection. That order is deliberate: connections opened after the change go to the new database.
2. The name is a DNS alias, and an answer can stay cached for some seconds after it changes. `h96pm` reconnected 13 seconds after the
   change, and still got k3s.
3. k3s came back as a replica. A replica accepts connections and answers reads, so the pool's own checks found nothing
   wrong, and every write failed with `cannot execute INSERT in a read-only transaction` (SQLState 25006).
4. Hikari replaces a connection only when it breaks or reaches its `maxLifetime`, 30 minutes by default, with a little
   jitter. The last failure came 29.5 minutes after the connections were opened.

## What went well

- **The budget saw the switchover**, with the raw counter and `increase()` agreeing to within one.
- **The switchover lost nothing**, and its pause, 50 s, was in line with the earlier 29-46 s.
- **The pause cost what was expected:** 15 failed cart requests in it, against about 14 estimated.

## What went poorly

- **One pod made the switchover 28 times worse**, and could have done so for any length of maxLifetime.
- **The first fix that came to mind was wrong.** `targetServerType=primary` in the database URL would stop EKS's app
  from starting while its database is a replica, and fail reads during the pause as well as writes.
- **The nightly destroy missed the EKS cluster afterwards.** Its job reported "Nothing in the EKS state" at 07:02 UTC,
  though the state held 71 entries, and the cluster was still running the next afternoon, at about $0.35 an hour. The check pipes
  `terraform state list` into `grep -q`, under `pipefail` and with its errors discarded, so any failure reads as an
  empty state.

## Action items

| Action | Type | Owner | Tracking |
|--------|------|-------|----------|
| Drop a pooled connection whose write is refused as read-only | mitigate | | PR #12, released 2026-12-27 |
| Rerun the switchover under load with PR #12: about 15 failed cart requests, not 417 | detect | | done 2026-12-28: 22, all in the pause ([below](#the-rerun-on-2026-12-28)) |
| Make the down scripts fail, not skip, when they can't read their Terraform state | prevent | | PR #13 |
| Decide whether the app should retry a write refused as read-only | mitigate | | open (from the cutover review) |

## The rerun on 2026-12-28

The same test on the first image with PR #12, released on 2026-12-27 with #15 (Spring Boot 4.1.4, after a Tomcat CVE
blocked the release of #12 on its own). Same setup as on 2026-12-26, and nothing was lost this time: k3s had followed EKS
until the nightly destroy, so its archive ended at the same WAL segment as EKS's. k6 ran `browse` with 20 VUs from 12:55,
and `db-switchover.sh eks` ran from 13:33:11 to 13:36:10.

| | 2026-12-26 | 2026-12-28 |
|---|---|---|
| Writes refused | 50 s | 49 s |
| Orders at the demotion, the same on both sides | 19,805 | 20,402 |
| Failed cart requests | 417 | **22** |
| By pod | 402 on `h96pm`, 7 and 8 on the others | 9, 8 and 5 |
| Last failed write | 17:02:56, 29.5 minutes after the pause | 13:34:17, as writes came back |
| App connections on the demoted database afterwards | 10 | 0 |
| Cart budget, read after the pause | -61 at 16:50 | -6.5 at 13:42 |

The pool dropped 23 connections at a write refused as read-only (SQLState 25006), spread over all three pods between
13:33:47 and 13:34:17, and 7 more when a database restarted (SQLState 57P01): k3s's at its demotion, EKS's after its
promotion. The other routes had 8 server errors: 2 on `/orders` and 6 on product reads, probably on connections the
restarts cut. None came after the pause: all routes' server errors together stayed at 30 through 13:43.

What this can't show: whether a pod reconnected to k3s's database on a cached DNS answer, as `h96pm` did. Refused writes
came from both databases in the pause, from EKS before its promotion and from k3s after its demotion. Either way, a pod
stuck on k3s would have kept failing after 13:34:17, and none did. The teardown left AWS empty, with both archives ending
at the same segment again.

## Where the numbers come from

k3s's Prometheus, read at 16:11, 16:50 and 17:10 (on 2026-12-28, at 13:04, 13:42 and 13:43), while both clusters were up; the API pods' logs; `pg_stat_activity` on
both databases; the `orders` table; `db-switchover.sh`'s own output; the nightly destroy's log; and the AWS APIs.
