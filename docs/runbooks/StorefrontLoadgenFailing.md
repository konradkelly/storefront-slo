# StorefrontLoadgenFailing

**Severity:** page. Fires when more than 5% of the load generator's requests failed in the last 5 minutes, and stays
true for 1 minute. It runs in Grafana Cloud, not in a cluster
([loadgen.json](../../grafana/cloud-alerts/loadgen.json), installed by
[grafana_cloud_alerts.py](../../scripts/grafana_cloud_alerts.py)), and posts to #alerts-page without Alertmanager.

## What it means

k6 on EC2 ([docs/eks.md](../eks.md#the-load-generator)) asks for the storefront by name, from the internet, as a
customer does. Its requests are getting no answer, or an error. A declined payment (402) or an out-of-stock order
(409) isn't a failure.

The clusters' alerts don't cover the way in. When the load balancer or the DNS name is broken, no request arrives, so
the SLOs have no errors to count, and the synthetic probe starts inside the cluster. If this is the only alert
firing, look there first.

Expect it about 2 minutes into an outage where requests are refused or get errors, and about 5 where they hang: each
of k6's shoppers then waits for its timeout, so failures come in slowly (141 s and 303 s in a local test, 2026-12-14).
It clears up to 8 minutes after the last failure.

## First five minutes

1. **Is another Storefront alert firing?** Then both views see it: follow that alert's runbook.
2. **What does k6 get back?**
   ```bash
   bash scripts/loadgen.sh status
   ```
   Its last log lines name the error: a timeout or a refused connection is the way in, `no such host` is DNS. In
   Grafana Cloud:
   ```
   sum by (status, error, name) (increase(k6_http_reqs_total{source="loadgen",expected_response="false"}[5m]))
   ```
   Status 0 means no answer at all.
3. **Which cluster is it?** The name's weights say where traffic goes, and your own address is admitted too:
   ```bash
   curl -s -o /dev/null -w '%{http_code} from %{remote_ip}\n' --max-time 5 http://storefront-slo.click/products
   ```

## Causes

| Cause | How to confirm | Mitigation |
|-------|----------------|------------|
| A load balancer doesn't admit the generator | Your own `curl` gets a 200, k6 times out. | Rerun `make up` or `make eks-up`: both look its address up. |
| The load balancer has no healthy target | Your `curl` fails too, while `StorefrontProbeFailing` is quiet. | `kubectl -n envoy-gateway-system get pods,svc`, and the NLB's target groups in the AWS console. |
| DNS | k6's log says `no such host`. | Read the weights: `(source scripts/lib/cutover.sh; dns_weight k3s; dns_weight eks)`. `none` means the record is gone: rerun that cluster's up script. Not `traffic-ramp.sh` without an argument: that starts a ramp. |
| EKS is the broken side of the cutover | k3s answers by its own IP. | All traffic back to k3s: `bash scripts/traffic-ramp.sh 0`. |
| One zone's load balancer address is dead | About a third of requests fail, in bursts of 10 s. | [ZoneOutage](ZoneOutage.md). |

## What it misses

- **The generator being off.** No requests means no failures, so a stopped k6 is quiet. `loadgen.sh status` says.
- **A few failures.** Anything under 5% stays quiet. Count those at the end of a soak (docs/eks.md).

## After

Postmortem ([template](../postmortem-template.md)). Measure the outage in minutes, from this alert: the clusters'
SLOs recorded none of it.
