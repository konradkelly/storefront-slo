# k3s on EC2 (Phase 4a)

The storefront on a cloud cluster you run yourself: one k3s server and two agents on EC2, one per zone in
us-east-1, with the same platform, SLO rules, dashboards and Argo CD delivery as kind.

**Since 2026-12-28 this is a documented alternative.** The storefront runs on EKS ([eks.md](eks.md)), and this
Terraform and its scripts are kept but not run on their own. `make up` refuses while the backup bucket records EKS's
database as the primary, because a new k3s would be a second one. To run k3s again, for example for a switchover test,
record it as the primary first: [eks.md, "EKS on its own"](eks.md#eks-on-its-own) says when that's safe.

```
terraform/aws/bootstrap   once: state and backup buckets, budget alert, GitHub OIDC role   (~$0/month, kept)
terraform/aws/k3s         make up / make down: VPC, nodes, IAM                  (~$0.19/hr while up)
k8s/overlays/k3s          what Argo CD deploys: base + S3 backups + GHCR image
scripts/k3s-up.sh         terraform apply → kubeconfig → Secrets → Argo CD, which installs the rest (k8s/platform)
```

## First time

1. **Bootstrap** (once per account):
   ```bash
   cd terraform/aws/bootstrap
   cp terraform.tfvars.example terraform.tfvars   # set budget_email
   terraform init && terraform apply
   gh variable set AWS_K3S_ROLE_ARN --body "$(terraform output -raw github_role_arn)"
   ```
   The budget covers the **whole account**, not only this project.
2. **A published image.** Argo CD deploys the digest that Release writes into `k8s/overlays/k3s`.
3. **Push** to main: Argo CD reads GitHub, not your working tree. That covers the platform too
   ([k8s/platform](../k8s/platform), `values-k3s.yaml`), not only the app.

## Daily use

```bash
make up      # ~10 min from nothing; rerun any time (also after your IP changes)
make down    # about $0/day; the database's backups stay, and the next make up restores them
```

`make up` prints the URLs. The API (6443) and HTTP (80) are open to your current IP only, SSH is closed, and a node
shell is `aws ssm start-session --target <instance-id>`. kubectl uses its own kubeconfig, which is never merged
into your main one:

```bash
export KUBECONFIG=~/.kube/storefront-k3s.yaml
kubectl --context k3s-storefront get nodes -L topology.kubernetes.io/zone
```

The nightly workflow (`.github/workflows/k3s-nightly-destroy.yml`, 07:00 UTC) destroys whatever is still up.

## Cost (us-east-1, on-demand)

| Item | Rate |
|------|------|
| 1 × t3.large (server) + 2 × t3.medium (agents) | $0.166/hr |
| 3 public IPv4 addresses (incl. the server's Elastic IP) | $0.015/hr |
| 3 × 30 GB gp3 | ~$0.010/hr |
| S3 backups, SSM parameters, data transfer | cents |
| **Total** | **~$0.19/hr, ~$4.60/day if left up** |

The server is the bigger node because it runs the control plane next to its pods: on 2026-11-11 the k3s process
alone used 1.9 GiB, and a 4 GiB server had under 800 MiB left with no load
([postmortem](postmortems/2026-11-06-k3s-server-memory-thrash.md)).

No load balancer (ServiceLB uses the nodes' own ports) and no NAT gateway. A NAT gateway gives instances in
*private* subnets a way out. These nodes sit in public subnets with their own addresses, so they reach the
internet directly. A NAT gateway ($0.045/hr + $0.045/GB) would cost more than all three nodes. The trade-off: the
security group is the only thing keeping inbound traffic out, where private subnets would add a second layer.
Phase 4b moves the nodes into private subnets.

## Keeping the data

In-cluster Prometheus stores to an `emptyDir`, so `make down` deletes every metric. With the Grafana Cloud
credentials in Parameter Store (setup: [k8s/monitoring/secrets/README.md](../k8s/monitoring/secrets/README.md), then
`scripts/secrets-push.sh`), `make up` also copies a curated subset to Grafana Cloud's free tier: the SLO results, request and payment
latency, checkouts, pool usage, restarts, node memory/disk/CPU, and Postgres archiving
([kps-remote-write.yaml](../k8s/platform/files/kps-remote-write.yaml)). Those series outlive the cluster (14 days on
the free tier), are labeled `cluster="k3s-aws"`, and the committed dashboards import directly. Screenshot or
link them in write-ups before they age out.

The database survives `make down`, the nightly destroy and Terraform replacing the instances. Their volumes go, but
its backups are in a bucket owned by `terraform/aws/bootstrap`, which none of those touch. When `make up` makes a new
database and finds a completed base backup in the bucket, it restores from it instead of starting empty:

1. It sets aside any backup that can't be restored. A backup needs every WAL segment from its start to its end, and
   on 2026-11-12 the newest one's last segment wasn't in S3: every restore attempt failed with "WAL ends before end
   of online backup". Its `backup.info` moves to `unrestorable/` in the same folder, which hides the backup from the
   restore. The restore replays every archived segment after whichever backup it starts from, so starting from an
   older one loses nothing.
2. It moves the archive from `storefront-db/` to `storefront-db-previous/` (copy, then delete). A new database only
   archives into an empty folder: on 2026-10-31 a new database couldn't archive at all ("Expected empty archive")
   until the old archive was deleted by hand.
3. It points Argo CD at [k8s/overlays/k3s-restore](../k8s/overlays/k3s-restore), which bootstraps the Cluster by
   recovery from `storefront-db-previous`: the newest complete base backup plus every archived WAL segment after it.

If no completed backup in the newest archive has all its WAL, `make up` stops. Going on would restore an older
archive and delete this one. `unrestorable/` shows what was missing. Either start empty (`make wipe-db`), or move
this archive to another folder (`aws s3 mv --recursive`) and rerun, which restores `storefront-db-previous`.

That backup was taken on the standby, CloudNativePG's default, at 03:00 on an idle database, and the next night's
was the same. A standby can't switch WAL, so the backup ended inside the segment the primary was still writing. With
nothing written, that segment was never closed and archived before the nightly destroy. The daily backup now runs on
the primary ([backups.yaml](../k8s/overlays/k3s/backups.yaml)), whose `pg_backup_stop` closes the segment so it's
archived within seconds.

While the cluster runs, `PostgresWalArchivingStuck` ([runbook](runbooks/PostgresWalArchivingStuck.md)) fires once a
closed segment has waited 15 minutes to be archived, so a failing or hung archiver shows up then, not at the next
restore.

The instances are destroyed without warning, so the restored database is as of its last archived WAL segment.
Postgres closes one at least every 5 minutes (`archive_timeout`), which puts the most you can lose at about 5 minutes
of writes.

On a rerun with the database already there, it keeps whichever overlay the database was created with. WAL with no base
backup to replay it onto is deleted.

To start with an empty database instead, run `make wipe-db` after `make down`. It deletes the database's backups and
leaves the Grafana snapshots.

## How long to run it

Size runs by the alert windows, not the calendar:

| Alert | Windows | Needs |
|-------|---------|-------|
| Page (fast burn) | 1h/5m, 6h/30m | 1-6 hours of data |
| Ticket (slow burn) | 1d/2h, 3d/6h | 1-3 days |
| Error budget | 28d | ~$100 of uptime; not worth it in 4a, and the 28-day figures stay partial |

| Run | Duration | Cost |
|-----|----------|------|
| Shakedown: `make up` works, fill in the list below | 2-3 h | ~$0.50 |
| Experiment sessions: control plane stop, agent stop, NetworkPolicy re-test, backup restore drill (all four done in one 2-hour session on Oct 29) | 2-4 h each | ~$0.60 each |
| Soak: steady low load, to see ticket alerts, daily backups, memory/disk trends on real data | 72 h (24 h if tight) | ~$14 ($4.60) |

About $15 for the whole phase. Give each session ~30 minutes of baseline load before breaking anything, so the
short windows have something to compare against.

**Soak run:**

```bash
make up && make keep HOURS=76          # the nightly destroy skips until then (capped at 7 days)
export KUBECONFIG=~/.kube/storefront-k3s.yaml
kubectl --context k3s-storefront -n storefront create configmap k6-script --from-file=loadtest/checkout.js
sed 's/name: k6-load/name: k6-soak/' k8s/loadtest/k6-job.yaml |
  kubectl set env --local -f - DURATION=72h VUS=20 K6_SUMMARY_MODE=disabled K6_NO_THRESHOLDS=true -o yaml |
  kubectl --context k3s-storefront apply -f -
# ...72 hours later
make down && make unkeep
```

20 VUs of the `browse` profile is about 10 checkouts a minute. At 2 VUs (0.5 a minute) a couple of unlucky failures
in a 30-minute window can page during a 2% slow burn, so the alerts would be testing noise instead of the design.

k6 pushes its own view to Prometheus (the "Load generator (k6)" panel), so a soak needs no end-of-test summary.
Turn the summary and thresholds off for long runs: with either on, k6 keeps every timing sample in memory. The
October soak's k6 grew to 1.3 GiB over 72 hours and took its node down to 7.8% free memory, just short of the
`NodeMemoryLow` ticket.

**SLO drill on the soak** (`k8s/monitoring/soak-drill.yaml`, `scripts/experiments/soak_drill.py`): after a day of
baseline, a 2% slow burn that should open a ticket and never page, remediated 30 minutes after the ticket; a day
later, a 30% fast burn that should page, remediated 5 minutes after the page. It runs in the cluster, so no laptop
has to stay on. Argo CD reverts `kubectl set env` within minutes, so a fault is an override on the storefront
Application (`spec.source.kustomize.patches`) that self-heal then holds in place, and remediation removes it. That
needs no credentials outside the cluster; a git commit per fault would mean a push key inside it. The drill logs a
timeline like the Phase 1 experiments, copies it to S3 next to the snapshots, and resumes after a restart:

```bash
# set SLOW_AT, PAGE_AT and END_AT in the manifest first
kubectl -n monitoring create configmap soak-drill-script --from-file=scripts/experiments/soak_drill.py \
  --from-file=scripts/experiments/snap.py
kubectl apply -f k8s/monitoring/soak-drill.yaml
kubectl -n monitoring logs -f deploy/soak-drill -c drill
```

For a hand-run fault in a short session, `scripts/experiments/k3s-fault.sh` commits the git knob
(`k8s/overlays/k3s/payment-fault.yaml`) instead. An Application override, while one is set, wins over the knob.

With a one-day baseline, expect the ticket after about 6.5 hours of slow burn, through the 3d & 6h pair: the "3d"
window holds only what exists, about 30 hours. With three full days of history it would take about 15 hours.

**Pictures:** a CronJob (`k8s/monitoring/grafana-snapshots.yaml`) renders both dashboards every hour through
Grafana's image renderer and copies them to the backup bucket. `make down` downloads them to `grafana-snapshots/`,
and the nightly destroy saves them as a workflow artifact first. For an extra set at any moment:
`kubectl -n monitoring create job --from=cronjob/grafana-snapshots snap-<event>`.

**Results, October 25-28.** Both drills behaved as designed. The slow burn opened a ticket after 6h 12m and never
paged, and the fast burn paged after 13m 45s. Postmortems:
[slow burn](postmortems/2026-10-26-k3s-soak-slow-burn.md), [fast burn](postmortems/2026-10-27-k3s-soak-fast-burn.md).
Across 72 hours: no container restarts, 4 of 4 daily base backups and 864 WAL files archived with no failures,
replication lag at most 1.5s, p95 checkout latency steady around 236 ms, and 1 failed k6 request in 4.26 million.
One problem: k6 grew to 1.3 GiB and took its node to 7.8% free memory (fixed in `cf74166`, see the soak run above).

![Checkout availability over the whole soak: the slow burn on Oct 26 and the fast-burn spike on Oct 27](postmortems/img/2026-10-28-k3s-soak-3d.png)

## What I had to run myself

Phase 4b is structured around this list: each row is something EKS, or another AWS service, takes over.

| Piece | How it works on k3s | What breaks, or what it costs you |
|-------|---------------------|-----------------------------------|
| **Control plane** | One k3s server (API server, scheduler, controllers, SQLite datastore) on an ordinary EC2 instance, which also runs workloads | Lose that instance and nothing can be scheduled, scaled or rolled out (see the experiment). No HA without 3 servers and embedded etcd. Upgrades are yours. |
| **Node provisioning** | Terraform `aws_instance` + user_data that installs a pinned k3s | Changing the k3s version replaces every node at once. No autoscaling, and a dead node stays dead. |
| **Node identity in the cluster** | Zone/region labels passed by user_data. Without them the API pods never schedule, because their zone spread uses `DoNotSchedule` | A cloud provider integration would set these. Here a wrong label is silent. |
| **Pod identity for AWS** | None. IMDSv2 with hop limit 1 hides the node role from pods, so the backup sidecar uses a static IAM access key in a Secret | The key never expires and lives in Terraform state and in the cluster. EKS Pod Identity replaces it with a role (`inheritFromIAMRole`). |
| **Cluster secrets** | Join token and admin kubeconfig in SSM Parameter Store, `--secrets-encryption` for etcd/SQLite | Rotation is manual. |
| **Load balancing** | ServiceLB claims port 80 on every node; the Elastic IP points at the server | All traffic enters through the server's IP. If the server stops, so does ingress, even though agents still run Envoy. |
| **Storage** | local-path: each PVC is a directory on one node's root disk | A Postgres volume dies with its node. WAL archiving and daily base backups to S3 cover data, not availability. |
| **Database backups** | CloudNativePG Barman Cloud plugin + cert-manager → S3, in a bucket that outlives `make down` ([Keeping the data](#keeping-the-data)) | Restoring into a new cluster is yours to script. The plugin runs one pod, and while it's down CNPG doesn't fail over at all (tested: 3m 57s with no failover). |
| **NetworkPolicy** | k3s's embedded kube-router enforces it (unlike kind's default CNI) | Same results as Calico on kind once a pod runs (`scripts/netpol-check.sh k3s`). But kube-router programs a new pod 0.3-0.9 s after it starts: until then its egress is open, and other pods' allow lists don't include it yet. |
| **Where system pods run** | Wherever the scheduler puts them. k3s doesn't taint its server, so it got the Postgres primary, the only CoreDNS replica and Alertmanager | Stopping the server took the database, DNS and alert delivery with the control plane. Stopping an agent moved its pods onto the server until the server stalled. A managed control plane isn't a node the scheduler can fill. |
| **Memory for the node itself** | Nothing reserved for k3s or the OS (`--kube-reserved`, `--system-reserved`) | An overcommitted node stalls instead of evicting pods. On the server, that stalls the control plane too. |
| **Node health** | `k8s/monitoring/node-alerts.yaml` (disk, memory) → ticket | You patch the OS and replace nodes yourself. |

Add a row whenever 4a makes you do something by hand.

## Experiment: stop the control plane, then an agent

Start k6 first, on a node the run won't stop: add `nodeSelector: {kubernetes.io/hostname: <agent-1 node>}` to the
soak command above. Then:

```bash
bash scripts/experiments/k3s-node-stop.sh server              # BASELINE_MIN=5 STOP_MIN=10 RECOVERY_MIN=15
STOP_MIN=7 bash scripts/experiments/k3s-node-stop.sh agent-0  # 7 min: past the 5-minute eviction
```

The script stops and starts the instance and logs a state line every 30 seconds. Two probers run on your machine:
one through the Elastic IP, and one through another node's own address, which shows what a load balancer in front
of every node would have kept serving. The probers count time rather than completed requests, so they see outages
that the SLIs miss (see below). Check where things run first: the outcome depends on which pods are on the node
you stop.

**Results, October 29.** Neither experiment paged, and both did far more damage than predicted.

- **Server, 10 minutes stopped:** a 12-minute total outage, not the ingress-only one predicted. The server also ran
  the Postgres primary, the only CoreDNS replica and Alertmanager. Without the API server no standby could be
  promoted, and without Alertmanager no alert could go out. The checkout SLI recorded no checkout attempts at all:
  every request took 30-60 seconds to fail, k6 waits for each answer before sending the next request, and no
  session got through its catalog pages to checkout. Real cost:
  30% of the 28-day catalog budget. Recorded: 0.3%. Service was back 45 seconds after the instance was running.
  [Postmortem](postmortems/2026-10-29-k3s-control-plane-stop.md).
- **Agent, 7 minutes stopped:** 47 seconds of failures, as predicted. Then the 5-minute eviction moved an API
  replica, Grafana and an Envoy proxy onto the server, which went from 72% to 97% memory, stalled, and took the
  control plane with it. Checkouts fell by 75% for ten minutes, until a manual reboot and moving the pods back.
  While the agent was down, the database operator couldn't reconcile: the backup plugin's only pod was on it. A
  follow-up test showed that CNPG doesn't fail over at all while that plugin is down.
  [Postmortem](postmortems/2026-10-29-k3s-agent-stop.md).

## Restore drill

Rebuild the database from S3 alone, into a separate namespace, and compare it with the live one at a named restore
point. Steps in [k8s/monitoring/restore-drill.yaml](../k8s/monitoring/restore-drill.yaml). A named target, unlike
a time, needs the `backupID` of the base backup to start from.

**Results, October 29.** The restore took **58 seconds** from `kubectl apply` to a ready primary: base backup plus
WAL replay to the restore point. At that point both databases had 43 orders, 89 order lines and 43 paid orders, and
an MD5 over every column of `orders` matched. The restored cluster stopped exactly at the restore point and
promoted itself to timeline 2.

What it doesn't cover: the database was 7 minutes old, so replay was short. And a WAL segment is archived when it
fills or after `archive_timeout` (5 minutes), so losing both instances at once can lose up to 5 minutes of writes.
