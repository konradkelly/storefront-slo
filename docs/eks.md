# EKS (Phase 4b)

The same storefront on Amazon EKS, replacing the pieces k3s made us run ourselves ([k3s.md](k3s.md), "What I had to
run myself"). It's being built in slices, each working before the next
([ROADMAP](ROADMAP.md#phase-4b-migrate-to-eks-later-sprint)):

1. **The cluster**: network, control plane, nodes, EKS add-ons, nightly destroy. *Done, checked on 2026-11-21 (below).*
2. **The platform**: Argo CD and `k8s/platform` on EKS, Envoy Gateway behind a Network Load Balancer, Postgres on
   EBS, backups through Pod Identity instead of a static key. *Done, checked on 2026-11-21 (below).*
3. **The database**: the EKS database as a replica of the k3s database through their S3 archives, and a switchover
   rehearsal both ways. *Done, checked on 2026-11-25 (below).*
4. **Secrets**: Parameter Store as the one source for the Slack webhooks, the Grafana Cloud token and the database
   password, turned into Secrets by External Secrets on EKS and by `make up` on k3s. *Done, checked on 2026-11-26
   (below).*
5. **The cutover**: VPC peering so the k3s app writes to whichever database is the primary, the database
   switched first, then traffic through weighted DNS (10% → 50% → 100%) on `storefront-slo.click`. *The peering
   and the database path: checked on 2026-11-28. The traffic ramp: checked on 2026-11-30. The real cutover: 2026-12-15.
   EKS without k3s: checked on 2026-12-20.*
6. **Zone failure**: Karpenter for capacity beyond the node group's three nodes, and an experiment that cuts one zone
   off under load ([below](#the-zone-failure-experiment)). *Run three times on AWS, 2026-12-06 to 2026-12-12
   ([postmortem](postmortems/2026-12-06-eks-zone-failure.md)).*

```
terraform/aws/bootstrap   once: state and backup buckets, budget, the CI role (now also allowed to destroy EKS)
terraform/aws/eks         make eks-up / make eks-down: VPC, EKS control plane, node group, add-ons, the NLB's
                          Elastic IPs, Pod Identity roles, Karpenter's IAM
k8s/platform              values-eks.yaml: the same app-of-apps, plus the AWS Load Balancer Controller and Karpenter
k8s/cluster/eks           the Gateway behind an NLB (k8s/gateway/gateway-eks.yaml), the gp3 StorageClass,
                          Karpenter's NodePool
k8s/overlays/eks          the k3s overlay, with backups through Pod Identity to eks/ in the bucket, and the
                          database as the k3s database's replica
terraform/aws/loadgen     make loadgen-up / make loadgen-down: one small instance running k6 for the cutover and soak
```

## Using it

Apply the bootstrap change once first. The nightly destroy's role needs it to destroy EKS, and without it a
forgotten cluster keeps running:

```bash
terraform -chdir=terraform/aws/bootstrap apply
bash scripts/secrets-push.sh   # once, and after changing a local secret file: the values into Parameter Store
make up          # k3s first, once: the EKS database is restored from k3s's archive (until the cutover: "EKS on its own")
make eks-up      # the cluster (15-20 minutes), then Argo CD installs the platform (10-30 more)
make peering-up  # peer the two VPCs, so the k3s app can write to the EKS database (the cutover)
bash scripts/db-switchover.sh eks   # make the EKS database the primary; `... k3s` switches back
make ramp        # then move traffic to EKS by DNS weight (below, "The traffic ramp")
make loadgen-up  # k6 on EC2 instead of your laptop, for the cutover and its soak (below, "The load generator")
make eks-down    # about 15 minutes
make eks-plan    # what would change, without changing it
bash scripts/netpol-check.sh eks   # the NetworkPolicies, enforced by the VPC CNI, and the Gateway through the NLB
```

`make eks-up` prints the addresses: the storefront on `http://<NLB IP>/products`, and Grafana, Prometheus and
Alertmanager on `<name>.<NLB IP>.sslip.io`. As on k3s, they answer only the IP you ran it from.

kubectl calls `aws eks get-token` for every request, so the AWS CLI must be logged in as the identity that ran
`make eks-up`: EKS made that identity the cluster admin. The API's public endpoint admits only the IP you ran it
from; rerun `make eks-up` after your IP changes.

The nightly destroy ([k3s-nightly-destroy.yml](../.github/workflows/k3s-nightly-destroy.yml)) destroys EKS as well
as k3s, and `make keep HOURS=…` keeps both.

## Cost (us-east-1, on-demand)

| Piece | Price |
|-------|-------|
| EKS control plane, standard support | $0.100/hr |
| 3 × t3.medium nodes | $0.125/hr |
| NAT gateway | $0.045/hr, plus $0.045 per GB through it |
| The NAT gateway's public IPv4 | $0.005/hr |
| 3 × 30 GB gp3 root volumes | about $0.010/hr |
| Network Load Balancer | $0.0225/hr, plus about $0.006 per unit of use (a lab barely uses one) |
| The database's internal NLB (slice 5) | $0.0225/hr |
| The NLB's 3 Elastic IPs | $0.015/hr |
| Postgres's 2 × 5 GiB gp3 volumes | about $0.001/hr |
| **Total** | **about $0.35/hr, $8.50/day** |
| The load generator, only while it's up (`make loadgen-up`) | $0.026/hr: a t3.small and its public IPv4 |
| Karpenter's nodes, only while it has launched some | $0.0416/hr each, at most 3 (the NodePool's limit). The zone placeholders may keep up to three running (below) |

The domain costs whether or not anything is up: the `.click` registration ($3/year) and its hosted zone
($0.50/month). Lookups are $0.40 per million, which a ramp doesn't come near.

That's about $0.14/hr more than k3s ($0.19/hr). The control plane costs about what the k3s server did. Most of the
difference is the NAT gateway and the load balancer, the two things that replace the server's public IP.

## Choices

| Choice | Why | What it costs |
|--------|-----|---------------|
| **Its own VPC** (10.50.0.0/16) and Terraform stack | The cutover runs both clusters at once, and `make down` destroys the k3s VPC. The clusters share only the backup bucket. | Nothing; a different CIDR keeps peering possible. |
| **Private subnets, one NAT gateway** | Nodes and pods have no public IPs. | If the NAT's zone fails, every node loses outbound traffic. Three NAT gateways would cost $0.09/hr more. |
| **S3 gateway endpoint** | Backups and the layers of EKS's own images (ECR serves them from S3) skip the NAT, and its per-GB charge. | Free. |
| **Kubernetes 1.35** | 1.34 (kind, k3s) leaves standard support on 2026-12-01, and extended support is $0.60/hr. 1.35 is supported until 2027-03-26, and one minor ahead is within the version skew policy. | kind and k3s are one minor behind until all three are upgraded. |
| **`upgrade_policy: STANDARD`** | At the end of standard support EKS upgrades the cluster instead of charging for extended support. | An upgrade you didn't choose, if one is ever left that long. |
| **Managed node group**, 3 × t3.medium, one per zone | AWS replaces and upgrades the nodes. | The group itself never grows past 3; Karpenter adds nodes beyond them. |
| **Karpenter** next to the node group, not instead of it | It launches a node in whichever zone a Pending pod can use, which a node group fixed at one per zone can't. The node group keeps everything on a normal day, Karpenter's own controller included. | Its instances and launch templates aren't Terraform's, so `make eks-down` terminates them itself. Up to $0.125/hr while it has nodes. |
| **Placeholder pods** holding 768Mi in each zone, at a priority below every real pod (`k8s/cluster/eks/capacity-reserve.yaml`) | A failed zone's pods take a placeholder's room in the other zones at once, with no new node. Karpenter can't do that: it doesn't know a zone is gone, and in zone-failure run 2 it launched the node they needed into the failed zone. `ScheduleAnyway` wouldn't stop it, because Karpenter treats preferences as required until they can't be met. | 2.3 GiB held on a normal day. Where a node has no room for its zone's placeholder, Karpenter runs a node for it: $0 to $0.125/hr, to be measured. |
| **Prefix delegation, 40 pods per node** | Without it the VPC CNI fits 17 pods on a t3.medium; this stack needs about 22 per node. 40 leaves room without letting one node take more pods than its memory holds. | Nothing measurable: each node reserves 542 MiB either way, sized for 17 pods, and has 3,293 MiB allocatable. |
| **IMDSv2 with hop limit 1** | Pods can't reach the node's IAM role, as on k3s. | Controllers that read instance metadata need their region and VPC passed in: the load balancer controller gets them in its values. |
| **EKS Pod Identity** for workloads | Short-lived credentials per service account: the EBS CSI driver, the load balancer controller, and the Postgres pods' backup sidecar, instead of k3s's static key. | A NetworkPolicy that lets the Postgres pods reach the agent on each node (169.254.170.23:80). |
| **NetworkPolicy by the VPC CNI** | k3s enforced it with kube-router, kind with Calico. | Nothing: `scripts/netpol-check.sh eks` gives the same results as on k3s. |
| **Access entries** (EKS API), not the aws-auth ConfigMap | Who can use the cluster lives in EKS and Terraform. | Only the identity that ran `make eks-up` is admin. |
| **No control-plane logs** | CloudWatch ingestion costs $0.50 per GB, and audit logs are large. | Turn on `api` and `audit` when debugging. |

## The platform (slice 2)

Argo CD installs the same app-of-apps as on kind and k3s (`k8s/platform`, `values-eks.yaml`), and EKS changes three
things.

**How traffic gets in.** A Network Load Balancer, made by the AWS Load Balancer Controller, sits in front of the same
Envoy Gateway. The NLB only gets packets into the VPC and across zones; Envoy still does the routing: the
HTTPRoutes, the hidden `/actuator`, and the canary's traffic split. Compared with k3s, where every request entered
through the server's Elastic IP, losing a node or a zone now only removes its targets.

| Setting | Why |
|---------|-----|
| Targets are the Envoy pods' IPs (`nlb-target-type: ip`) | The VPC CNI gives pods VPC addresses, so the NLB sends straight to them, not through a port on every node. |
| Cross-zone load balancing on | Two Envoy pods across three zones leave one zone without one, and the monitoring hostnames use one of the NLB's addresses. Every address must reach every pod. |
| Three Elastic IPs from Terraform | The controller makes the NLB halfway through Argo CD's sync, but the monitoring UIs need their `<name>.<ip>.sslip.io` hostnames up front. These cost the same as the NLB's own public IPs. |
| `loadBalancerSourceRanges`: your IP only | As on k3s, where the security group admitted only `admin_cidrs`. The controller turns it into the NLB's security group rules. |
| The controller's own Gateway API support off | Envoy Gateway owns the Gateway resources here. |
| The controller's Service webhook off | Its `failurePolicy` is `Fail`, so while the controller was down no Service could be created anywhere in the cluster. The Gateway's Service names its load balancer class itself. |
| The webhooks' certificate from cert-manager | Otherwise the chart makes a new CA on every render, and Argo CD renders it again and again. On 2026-11-25 the webhooks trusted one CA while the controller served another's certificate, every TargetGroupBinding failed x509 verification, and the NLB was never made. |
| Envoy pods spread across zones, preferably | Losing a zone leaves one Envoy. Preferred, not required, so a replacement still starts while a zone is down. |
| Two Envoy Gateway controllers, in different zones, with a PDB of 1 | The proxies get their endpoints from the controller. The first zone-failure run lost the only one, and for 6 minutes nothing could tell the proxies that the zone's API pod was gone. Every replica serves the proxies, not only the leader. |

**Storage.** The default StorageClass is gp3 on EBS (`k8s/cluster/eks/storageclass.yaml`), with
`WaitForFirstConsumer` so each volume is made in its pod's zone. An EBS volume outlives its node, unlike k3s's
local-path directories, but can only attach to a node in its own zone. Postgres gets 5 GiB, not the base's 1 GiB: its
WAL alone can reach about 1 GB in a burst of writes, and EBS enforces the size, which local-path doesn't. 45 minutes of
heavy checkouts (about 315 a minute, 2026-12-20) took the primary's volume from 193 to 383 MB, 8% of it. It was still
growing when the load stopped: the WAL was at 321 MB, and Postgres keeps at least 512 MB (`wal_keep_size`) before it
removes any.

**Backups.** The EKS overlay is the k3s overlay plus patches (`kubectl kustomize` both and diff them):
- the Barman Cloud sidecar gets credentials from Pod Identity, not the static key;
- it writes to `eks/` in the bucket, the only prefix its role may write, so the EKS database can't touch the k3s
  archive (`storefront-db/`);
- a NetworkPolicy lets the Postgres pods reach the Pod Identity agent.

The EKS database is the k3s database's replica (slice 3, below). A previous EKS run's archive moves to
`eks/storefront-db-previous/`, because a new database only archives into an empty folder.

Not on EKS yet: the hourly Grafana dashboard snapshots (k3s only, and they'd need Pod Identity too), and the
`--kubelet-insecure-tls` flag kind needs on metrics-server is still set.

## The database (slice 3)

One database in two clusters: CloudNativePG's distributed topology. Each cluster's Postgres archives to its own
folder in the bucket (k3s to `storefront-db/`, EKS to `eks/`) and, while it isn't the primary, replays the other's.
The clusters never connect to each other: all replication goes through S3.

```
            k3s (primary)                                  EKS (replica)
  app -> Postgres --WAL--> s3://…/storefront-db/ --replay--> Postgres <- app (reads work, writes fail)
         Postgres <-replay-- s3://…/eks/        <--WAL--    Postgres
```

- **Bootstrap.** `make eks-up` needs k3s's archive, not k3s itself. It checks that the archive has a completed base
  backup, and the EKS database is created by restoring that backup
  (`k8s/overlays/eks`). Restoring keeps the system identifier, which the switchover checks. The EKS backup role
  may read `storefront-db/` but write only `eks/`.
- **The password.** The roles are replicated, so the EKS app has to log in with k3s's password, and CloudNativePG
  sets the app user's password from the Secret at promotion. So both clusters' `storefront-db-app` comes from the same
  parameter (slice 4, below).
- **Lag.** WAL reaches S3 when a segment closes: when it fills, or after `archive_timeout`, which is 5 minutes. So
  the replica can be up to about 5 minutes behind while the primary is idle. The switchover doesn't lose those
  minutes; it waits for them.
- **While EKS is the replica**, its app serves reads. Writes fail, and the two scheduled jobs (restock,
  reservation sweep) log read-only errors.

**The switchover** ([scripts/db-switchover.sh](../scripts/db-switchover.sh)) moves the primary role:
1. It switches WAL on the primary and waits until the replica has replayed past that point, so the write stop is
   short.
2. It demotes the primary. Postgres stops writes, archives its last WAL and writes a *demotion token*: its last
   position, timeline and system identifier.
3. It waits until the replica has replayed up to the token's position, then compares every row on both sides
   while neither can take writes. (Until 2026-12-12 it compared after promotion, and new writes from a running load
   test looked like lost data.)
4. It promotes the replica with that token. CloudNativePG replays up to the token's position before promoting, so
   nothing written before the demotion is lost. Without the token it would be a failover, and the old primary would
   have to be rebuilt.
5. It takes a base backup on the new timeline, and checks that the old primary replays the new one's archive. That
   check is what makes switching back possible.

`primary` and the token are per-cluster overrides on the storefront Argo CD Application, not git, because steps 2
and 4 must reach the two clusters in order. The root app leaves that field alone, so the override survives Argo CD
and reruns of `make up`/`make eks-up`. The soak drill now removes only its own patch from the same list.

**Before a nightly destroy, switch back to k3s.** `make up` restores k3s from its own archive, which holds nothing
written while EKS was the primary.

The app's traffic doesn't move here: each cluster's app uses its own database, so after a switchover the old side's
writes fail. Slice 5 fixes that: with the VPCs peered, both apps write to whichever database is the primary, and only
then does traffic move through DNS.

## Secrets (slice 4)

The values that can't be in git live in Parameter Store, under `/storefront/`. Standard parameters are free;
SecureString ones are encrypted with the AWS-managed `aws/ssm` key.

| Parameter | Becomes | Used by |
|-----------|---------|---------|
| `slack/page-url`, `slack/ticket-url` | `monitoring/alertmanager-slack` | Alertmanager's Slack receivers |
| `grafana-cloud/url` (plain), `grafana-cloud/user`, `grafana-cloud/token` | `monitoring/grafana-cloud` | Prometheus's remote write |
| `db/app-password` | `storefront/storefront-db-app` | the app, and both databases' owner role |

- **Putting them there:** [scripts/secrets-push.sh](../scripts/secrets-push.sh) reads the gitignored local files
  (`alertmanager/secrets/`, `k8s/monitoring/secrets/grafana-cloud.env`) and generates the database password once.
  Values go to AWS in a request body from a 0600 file, never on a command line, and are never printed. They're in
  neither git nor Terraform state.
- **EKS:** External Secrets (wave -4) reads them with a Pod Identity role that may only read `/storefront/*`
  (`terraform/aws/eks/platform.tf`). The two monitoring Secrets come from `k8s/cluster/eks-secrets`, synced at wave
  -3 by its own Application because Alertmanager and Prometheus need them in that wave. The database's comes from
  `k8s/overlays/eks/db-app-secret.yaml`, a wave ahead of the Cluster. External Secrets rereads them hourly.
- **k3s:** pods there have no AWS identity, so `make up` reads the same parameters with your AWS login and creates
  the same three Secrets. That costs no new access key, and k3s goes away after the cutover.
- **kind** still reads `alertmanager/secrets/` directly: it may run with no AWS login at all.

**The database password** is generated once and never overwritten, because a database restored from the archive
keeps the role's old password until CloudNativePG sets it again at bootstrap or promotion. Both overlays name
`storefront-db-app` in their bootstrap, so every new database (initdb or restore) takes the parameter's value.
Rotating it isn't scripted or tested yet.

## The cutover (slice 5)

Database first, then traffic. After a switchover the old cluster's database replays WAL and takes no writes, so an app
can only follow the primary if it can reach the other cluster. The two VPCs are peered for that, one way in practice:
the k3s app writes to the EKS database. The EKS app always uses its own database, so EKS gets traffic only while
its database is the primary:
- **the cutover:** switch the database to EKS while all traffic is still on k3s. The k3s app now writes to EKS over
  the peering. Only then does DNS move traffic to EKS;
- **a rollback:** move all traffic back to k3s first, then switch the database back.

```
            k3s                                                     EKS
  app -> storefront-db-primary --(switchover)--> storefront-db-eks --peering--> internal NLB -> Postgres primary
           (alias: own -rw normally)              10.50.{63,95,127}.250            (k8s/overlays/eks/db-cross-cluster.yaml)
```

- **The peering** ([terraform/aws/peering](../terraform/aws/peering)) is its own stack, because it needs both VPCs and
  each comes and goes on its own. `make peering-up` applies it, with routes both ways and nothing else. Both down
  scripts remove it first, so neither VPC is deleted under it.
- **The NLB** is internal, on three addresses Terraform keeps out of the VPC CNI's hands (a /28 reserved at the top
  of each private subnet). That lets the k3s side name them in git (a selectorless Service and its EndpointSlice),
  and EKS's NetworkPolicy admit exactly them on 5432. Its security group admits only the k3s VPC.
- **The alias.** The k3s app connects to `storefront-db-primary`, an ExternalName Service, normally for its own
  `storefront-db-rw`. `scripts/db-switchover.sh` repoints it, through the same kind of override on the storefront
  Application as the database's `primary`, just before the demotion. Connections the app opens after that go to the
  new primary, and the ones still open to the old one close when it's demoted, after it has kept what they wrote.
  Repointing the alias doesn't change the Deployment, so it doesn't start a canary release.
- **Checks:** before switching to EKS, the script checks that the k3s app reaches the EKS database over the peering.

**Checked on 2026-11-28**, four switchovers (to EKS and back, twice). Writes stopped for 44, 37, 34 and 38 s, against
29-34 s in slice 3: repointing the alias adds 6-7 s. Every row matched on both sides each time. After each switch to
EKS, a cart item POSTed to the **k3s** storefront (HTTP 201) was in EKS's database, and the k3s replica had it within
seconds; after each switch back, k3s wrote locally again. Three things broke on the way, all fixed:
- Argo CD ignores EndpointSlices by default (`resource.exclusions` in its install), so the k3s Service for the EKS
  database synced with no addresses. [k8s/argocd/argocd-cm.yaml](../k8s/argocd/argocd-cm.yaml) now pins the default
  list without EndpointSlice.
- The script requested the post-switchover base backup before CloudNativePG's restart of the new primary, and the
  backup failed with "the database system is shutting down". It now waits for that restart first, and stops at once
  if a backup fails.
- Argo CD writes the Application's status every few seconds, so the script's patches, which carry the
  resourceVersion they read, sometimes got 409 Conflict. They now read again and retry.

### The traffic ramp

`storefront-slo.click` has one weighted A record per cluster, and Route 53 answers each lookup with one of them, in
proportion to their weights:

| Record | Points at | Made by | Weight when made |
|--------|-----------|---------|------------------|
| `k3s` | the server's Elastic IP | `terraform/aws/k3s/dns.tf` | 100 |
| `eks` | the NLB's three Elastic IPs | `terraform/aws/eks/dns.tf` | 0 |

- **Each record lives in its cluster's stack**, so it goes when the address it names is released, nightly destroy
  included. A record left behind would send the name to an IP that AWS gives someone else next. The nightly role may
  only delete A records on this one name (`terraform/aws/bootstrap`).
- **Terraform sets the weight once**; [scripts/traffic-ramp.sh](../scripts/traffic-ramp.sh) owns it after that
  (`ignore_changes`), so rerunning `make up` mid-ramp doesn't move traffic back.
- **TTL 10 s.** The load balancers admit only your IP and the load generator's, so the only client is k6, on one of
  the two, behind one resolver. It gets one answer per TTL: a 10-minute step makes about 60 lookups, so the split it gets is close to
  the weight, though not exact. k6 needs `DNS_TTL=10s` to look the name up again (by default it caches for 5 minutes)
  and to open new connections each session, because a kept-alive connection never moves.
- **No Route 53 health checks.** AWS's checkers would need the load balancers opened to their address ranges, and
  the ramp watches each cluster's SLOs, which says more than a TCP check. So DNS doesn't fail over on its own.

`make ramp` (`bash scripts/traffic-ramp.sh`) runs 10% → 50% → 100% to EKS, holding each step for `HOLD_MINUTES`
(default 10). Every minute it prints each cluster's requests per second, its failed and slow checkout ratios, and the
share that actually reached EKS. If either cluster pages (a `Storefront*` alert with `severity: page`), or a cluster's
Prometheus doesn't answer for 3 minutes, the ramp sends everything back to k3s and stops. Before and after, it prints
both clusters' 28-day error budgets: the cutover's cost, for its review. `PERCENT=n` sets one step without holding;
`PERCENT=0` is the rollback.

The two halves check each other, so they can't run in the wrong order:
- the ramp won't give EKS any weight until EKS's database is the primary and the k3s app writes to it;
- `db-switchover.sh k3s` won't start while EKS has any weight;
- a *new* k3s won't start while EKS's database is the primary: the bucket says so, or EKS has weight. It would
  restore its own archive as a second primary, with a record at weight 100. Starting k3s as EKS's replica isn't
  scripted.

The ramp warns if `K3S_KEEP_UNTIL` isn't set: tonight's destroy would take EKS's database while it's the primary. k3s's
next restore should have all but the last few minutes of what EKS wrote, because k3s archives it too while it's the
replica (checked on 2026-12-16). The cutover runs with `make keep HOURS=30`.

```bash
make keep HOURS=30
make load DURATION=30h                  # k6 on the load generator (below), all on k3s for now
bash scripts/db-switchover.sh eks       # the database first; traffic still all on k3s
make ramp                               # 10 -> 50 -> 100, about 30 minutes
# rollback: make ramp PERCENT=0, then bash scripts/db-switchover.sh k3s
```

**Checked on 2026-11-30.** Both clusters ran from `feat/eks-dns`. The database was switched to EKS first, then k6 sent
traffic through the name (`DNS_TTL=10s`, 5 VUs, about 4 req/s), and `make ramp` ran its three steps of 10 minutes:

| Weight to EKS | Share that reached EKS, per minute | Mean | Pages | Failed or slow checkouts |
|---|---|---|---|---|
| 10% | 2% most minutes; 12-23% in four | 8.6% | none | 0.0% on both |
| 50% | 24-76% | 46.6% | none | 0.0% on both |
| 100% | 80% in the first minute, then 98-99% | | none | 0.0% |

- **The split is lumpy, and right on average.** One client behind one resolver gets one answer per 10 s TTL, so traffic
  moves in bursts, not request by request.
- **The 2% floor is the synthetic probe.** Each cluster's blackbox probe fetches through its own Gateway (about
  0.07 req/s) whatever DNS says, so EKS showed 2% at weight 0, and k3s kept 0.07 req/s at weight 0.
- **The first minute at 100% read 80%**, because the rate is over 2 minutes; the next read 98%.
- **The peering cost nothing visible.** At 10% and 50%, k3s's checkouts wrote to EKS's database over it, and none was
  slower than 500 ms.
- **The budget spent: none.** Every 28-day budget read 100.0% before and after, on both clusters. EKS's checkout
  budget read "-" before, when it had never had a checkout.
- **The order check held:** with EKS at weight 100, `db-switchover.sh k3s` stopped before touching either database.

Then the rollback: `traffic-ramp.sh 0`, and `db-switchover.sh k3s`, which now went ahead (EKS's weight 0). Writes
stopped for 46 s, against 34-44 s for part 1's switchovers. The data matched on both sides (4,031 orders, the same
hash of every row), and EKS replayed k3s's new timeline (24) within 6 s. Both storefront Applications were left with
no overrides. k6's hour had ended by then, so this switchover ran without load.

**Under load, on 2026-12-26** ([postmortem](postmortems/2026-12-26-switchover-under-load.md)): k6 with 20 VUs on k3s,
then `db-switchover.sh eks`. Writes were refused for 50 s, which cost 15 cart requests, and the same 19,805 orders were
on both sides. Every failure reached the error budget, and the cart's page fired. But one API pod reconnected to k3s's
database on a cached DNS answer as it was demoted, kept those connections after it became a replica, and failed every
write for 29.5 minutes: 402 more. PR #12 makes the pool drop such a connection at its first refused write.

**Again on 2026-12-28, with PR #12** ([the rerun](postmortems/2026-12-26-switchover-under-load.md#the-rerun-on-2026-12-28)):
writes were refused for 49 s, the same 20,402 orders were on both sides, and 22 cart requests failed, all within the
pause. No connection stayed on k3s's database.

### EKS on its own

After the cutover, EKS doesn't need k3s. Every database's archive outlives its cluster in the backup bucket, and the
bucket also records which cluster's database is the primary: `s3://storefront-k3s-backups-<account>/primary`, one word,
`k3s` or `eks`. `db-switchover.sh` writes it at each promotion, because its other record of that, the overrides on the
Argo CD Applications, goes with the clusters. With no record, it's k3s, as git has it.

When `make eks-up` makes a new database, the record decides what it restores:

| `primary` says | EKS's new database | Overlay |
|---|---|---|
| `k3s`, or nothing | k3s's replica, from k3s's archive (`storefront-db/`), as before | [k8s/overlays/eks](../k8s/overlays/eks) |
| `eks` | the primary, from EKS's own archive (`eks/`). k3s isn't needed | [k8s/overlays/eks-primary](../k8s/overlays/eks-primary) |

- **As k3s's restore does** ([k3s.md](k3s.md#keeping-the-data)): it sets aside backups missing WAL, moves the archive
  from `eks/storefront-db/` to `eks/storefront-db-previous/`, and restores the newest complete backup and all the WAL
  after it. The two scripts share that code ([scripts/lib/archive.sh](../scripts/lib/archive.sh)). With no complete
  backup in either folder, it stops.
- **The name follows.** EKS's DNS record is made at weight 0. When EKS's database is the primary and k3s has no record,
  `eks-up` sets EKS's weight to 100 once everything is Healthy. With k3s up too, it leaves the weights to the ramp.
- **A rerun keeps the database's overlay**, as `k3s-up` does: switching an existing primary back to the default overlay
  would make it k3s's replica again.
- **k3s stays out.** A new k3s would restore its own archive as a second primary, so `make up` refuses while the
  record says `eks`. While k3s ran as EKS's replica it archived what EKS wrote too, so its archive is current up to its
  own teardown, and no further.
- **Going back to k3s first** means choosing which archive is current. If k3s's is (both clusters went down together),
  record it by hand and run `make up`:

  ```bash
  echo k3s | aws s3 cp - s3://storefront-k3s-backups-$(aws sts get-caller-identity --query Account --output text)/primary
  ```

  If EKS ran on its own after k3s went, k3s's archive is behind, and that would lose what EKS wrote since.

**Checked on 2026-12-20**, with `eks` recorded and no k3s cluster up. The record was written by hand, because the
cutover came before `db-switchover.sh` wrote one:
- EKS's database came up as the primary, from its own archive, with the 19,353 orders the soak had left;
- the new database archived into a fresh `eks/storefront-db/`, base backup included;
- `storefront-slo.click` sent everything to EKS;
- 45 minutes of `checkout-stress` with 20 VUs added 14,282 orders, and the database then held exactly both, 33,635.
  14 of the new ones were simulated payment failures. There were no 5xx, and checkout p99 was 0.25 s;
- each API pod restarted 3 or 4 times at first, because it started before the database accepted connections.

A checkout latency ticket fired, most likely at the start: three checkouts took over 0.5 s in the first two minutes, and
a new cluster's Prometheus has no history to weigh them against. Over the whole run it was 10 of 14,282 (0.07%, budget
1%).

k3s's archive was behind from then until 2026-12-26, when k3s ran as EKS's replica again and archived EKS's writes too.
After the rerun's teardown on 2026-12-28, both archives end at the same WAL segment.

### The load generator

The cutover's soak runs for a day, longer than a laptop should have to stay on and awake. So k6 runs on a small
instance instead ([terraform/aws/loadgen](../terraform/aws/loadgen), [scripts/loadgen.sh](../scripts/loadgen.sh)),
and the laptop is needed only for the cutover's scripts, about 15 minutes:

```bash
make loadgen-up                        # first: make up and make eks-up admit its address (3-4 minutes)
make up && make eks-up                 # or rerun them, if they were already up
make load DURATION=30h                 # bash scripts/loadgen.sh start 30h; VUS=, PROFILE=, BASE_URL= optional
bash scripts/loadgen.sh status         # running or not, its settings, its last log lines
bash scripts/loadgen.sh stop
make loadgen-down                      # or let the nightly destroy take it
```

- **One t3.small in its own VPC**, with an Elastic IP and no inbound rule at all. `loadgen.sh` runs its commands
  through SSM Run Command, with your AWS login, so there's no SSH key. $0.026/hr, and the nightly destroy removes it
  like the clusters, unless `make keep`.
- **The allowlists.** `make up` and `make eks-up` look up its address by its tag and admit it next to yours, on HTTP
  only: the k3s security group's port 80 (`http_cidrs`) and EKS's NLB (`adminCidrs`). The Kubernetes APIs stay yours
  only. A load generator that comes up after a cluster isn't admitted until that cluster's up script runs again, and
  `loadgen.sh start` says so (its first GET times out). One that goes away stays on the lists until the next run.
- **k6 is pinned**, v2.3.0 as everywhere else, checked against the release's SHA-256, and `loadtest/checkout.js` is
  copied in at `terraform apply`: a changed test means a new instance (the address stays).
- **k6 runs as a systemd service**, with `DNS_TTL=10s` as on the laptop. If it fails, it restarts after 30 s, and the
  duration starts over. That covers a cluster not yet admitting it: the test's setup gives up after 30 s without a 200.
  A run that ends normally stays stopped. No end-of-test summary and no thresholds, so k6 doesn't keep 30 hours of
  timing samples in memory.
- **Its metrics go to Grafana Cloud**, with the credentials `secrets-push.sh` put in Parameter Store, read when k6
  starts, never in user data. Trends go as p95, p99 and max, as the in-cluster k6 Job sends them, and every series
  carries `source="loadgen"`: `sum by (status) (rate(k6_http_reqs_total{source="loadgen"}[5m]))` is the soak from
  the client's side, which no cluster's Prometheus sees, and survives either cluster going down. Expect a few hundred
  series.
- **One alert reads them**, in Grafana Cloud, because no cluster can see its own front door fail: with the load
  balancer or the name broken, nothing arrives, so nothing counts as an error, and the synthetic probe starts inside
  the cluster. [StorefrontLoadgenFailing](runbooks/StorefrontLoadgenFailing.md) pages #alerts-page when over 5% of
  k6's requests failed in 5 minutes. `python scripts/grafana_cloud_alerts.py apply` installs it, once, with a token
  of its own ([README](../k8s/monitoring/secrets/README.md)); `remove` deletes it.
- **Counting a soak's failures** takes `max_over_time`, not `increase`: a few failures can arrive as one sample, and
  `increase` sees no rise in one point. This is the count since k6 started, and "No data" means none:
  `sum(max_over_time(k6_http_reqs_total{source="loadgen",expected_response="false"}[30h]))`.
- **Load during the switchover is fine now**: `db-switchover.sh` compares the data before promoting, with writes
  stopped on both sides. So start the load first, and the switchover's pause in writes is finally measured under
  traffic.

The laptop's k6 still works for a short run, from the repo root:

```bash
MSYS_NO_PATHCONV=1 docker run --rm -e BASE_URL=http://storefront-slo.click -e DNS_TTL=10s -e DURATION=60m \
  -v "$(cygpath -w "$PWD/loadtest"):/scripts:ro" grafana/k6:2.3.0 run /scripts/checkout.js
```

**The real cutover ran on 2026-12-15**, with 30 hours of load: 3 failed requests, at the database switchover, and then
29.5 hours on EKS alone without an alert or a server error ([review](postmortems/2026-12-15-eks-cutover.md)). Since
2026-12-20, EKS has also come back without k3s ([above](#eks-on-its-own)).

## The zone-failure experiment

The ROADMAP's question: when a zone fails under load, do the zone spread, the PDBs and Karpenter keep the
availability SLO without anyone stepping in? And how does that compare with Phase 4a's k3s control-plane stop
([postmortem](postmortems/2026-10-29-k3s-control-plane-stop.md))?

**Capacity: Karpenter** (v1.15.3; [karpenter.tf](../terraform/aws/eks/karpenter.tf),
[karpenter.yaml](../k8s/cluster/eks/karpenter.yaml)). The node group's three nodes run at 60-71% of their memory
requested, so one zone's pods may not fit on the other two (in run 1 they did; in run 2 two of them didn't). Karpenter
launches nodes like the node group's (t3.medium,
AL2023, 40 pods, hop limit 1) for pods that can't be scheduled, at most three, and removes them 5 minutes after they're
no longer needed. Compared with Karpenter's own setup:
- Terraform makes the nodes' instance profile, so the nightly destroy, which never talks to Kubernetes, can delete it.
  One Karpenter made would block deleting the role.
- There's no interruption queue. It warns of Spot interruptions and maintenance, and these on-demand nodes live for
  hours.
- Its nodes have their own IAM role. EKS made an access entry for the node group's role, and a second entry for the
  same role would conflict.
- Zonal shift is on, for the cluster and in Karpenter: with an ARC zonal shift started, EKS drops the zone's endpoints
  and Karpenter launches nothing there. EKS also cordons the zone's nodes and stops evicting their pods (run 3, below).

**Failure: a network ACL, not a termination.** The zone's private subnet moves onto a deny-all ACL that Terraform keeps
unused ([network.tf](../terraform/aws/eks/network.tf)). Its nodes keep running, but they can't reach the control
plane, the other zones or the NAT, and nothing can reach them, which is how a zone outage looks from inside.
Terminating the nodes would be easier on Kubernetes, which would see them go away at once. The public subnet stays up,
so the NLB keeps its address in that zone, and so does the NAT gateway in the first zone. A zone that loses those too
is a harsher, separate run.

```bash
bash scripts/experiments/eks-zone-failure.sh plan        # which zone holds what; changes nothing
bash scripts/experiments/eks-zone-failure.sh us-east-1b  # ~41 min: 5 baseline, 20 cut off, 15 recovery
ZONAL_SHIFT_MIN=3 bash scripts/experiments/eks-zone-failure.sh us-east-1b   # plus an ARC zonal shift at +3 min
bash scripts/experiments/eks-zone-failure.sh restore     # by hand, if a run died without its trap
```

Cut the zone that holds the database primary, which `plan` shows. Start a zonal shift before the evictions at about
+6 minutes, or it comes after Karpenter's first decision: 3 minutes, not 8.

Before merging this slice, apply the bootstrap change (`terraform -chdir=terraform/aws/bootstrap apply`): the
nightly destroy's role may now delete the `storefront-eks-*` instance profile, and fails without it.

It needs EKS's database to be the primary (`db-switchover.sh eks`), or checkouts would fail regardless. Then run k6 through the name in another terminal, as
for the ramp, and give EKS weight 100 (`bash scripts/traffic-ramp.sh 100`). The script runs a prober through each of the
NLB's three addresses, and logs a state line every 30 s plus events: a node's Ready changing, each Karpenter node claim,
and a change of database primary. At the end it saves the placement before, during and after, the events, Karpenter's
log and the database's status.

### Run on 2026-12-06, 2026-12-11 and 2026-12-12

Three runs, each cutting the zone with the database primary
([postmortem](postmortems/2026-12-06-eks-zone-failure.md)):

| | Run 1 (us-east-1b) | Run 2 (us-east-1a) | Run 3 (us-east-1c, zonal shift at +3 min) |
|---|---|---|---|
| Failures, per prober | about 6 minutes | 80 s, 16 requests | 70 s, 14 requests |
| Database failover | about 1 min 45 s | within 82 s | within 82 s |
| Pods replaced | after the 5-minute eviction | two stayed Pending all 20 minutes | none: evictions cancelled |
| Karpenter | launched nothing; everything fit | launched a node in the cut zone, which never joined | launched nothing |

What each showed, against what was expected before running:
- **Nodes went NotReady** 60-80 s after the cut, and the database failed over at the same moment every time, with no
  data lost. After the fix below, failures stopped exactly then: about 80 s is the floor while there's one primary.
- **Run 1's 6 minutes** came from the only Envoy Gateway controller being in the cut zone. Nothing could take the
  zone's API pod out of the proxies' endpoints until the controller was evicted and restarted. Two controllers in
  different zones (commit 9260dc4, the platform table above) brought run 2 down to 80 s.
- **Karpenter couldn't tell the zone was gone**, as expected. In run 2 the API's replacement and the controller's
  replacement didn't fit on the two nodes left, and Karpenter launched their node in the cut zone: with
  `DoNotSchedule` zone spreads, that was the only zone it counted as missing a pod. The node never joined, and
  Karpenter deleted it after its 15-minute registration timeout. Since then, placeholder pods hold room in every zone
  for such pods (the Choices table); not yet tested in a run.
- **A zonal shift doesn't fix that, it stops everything.** In run 3, 48 s after the shift started, EKS cordoned the
  zone's node and Kubernetes cancelled the evictions of all its pods. The EKS docs say so ("Pods are not evicted from
  the nodes"). That suits a zone that is degraded but running. For a zone that is gone, its single-replica pods stay
  down until the shift ends.
- **The old database instance** waited for its zone and rejoined as the replica, as expected: its EBS volume can't
  attach anywhere else.
- **The NLB** gave the same results through all three addresses. No run had an Envoy proxy in the cut zone, so a
  target going away is still untested.
- **Monitoring is where the expectation was wrong.** Prometheus and Alertmanager keep their data in an emptyDir, not
  on a zonal volume, but both are StatefulSets, and a StatefulSet doesn't replace a pod on an unreachable node at all.
  In run 1 Prometheus was in the cut zone and measured nothing for 20 minutes. In run 3 Alertmanager was, and no alert
  could have been sent. Since then there are two Alertmanagers in different zones (`kps-values-eks.yaml`). Prometheus
  stays one, and the [zone outage runbook](runbooks/ZoneOutage.md) has the steps that let it start elsewhere.

Fixed during the runs: the probers got no zone names in run 1, because `aws.exe` ends some output lines with a
carriage return; an `aws()` wrapper in the script strips it. Fixed after the runs: the state line now shows the
alerts firing and how many Alertmanagers are ready, its API column counts ready pods instead of reading the Argo
Rollout's status (stale in run 3, when the Rollouts controller was in the cut zone), and `plan` lists every pod but
DaemonSets', marking those nothing replaces while their zone is gone. The postmortem has the full list of
follow-ups.

## What `make eks-down` cleans up

Kubernetes creates AWS resources that Terraform doesn't own:
- load balancers, target groups and security groups, from the AWS Load Balancer Controller;
- EBS volumes, from the EBS CSI driver;
- network interfaces, from the VPC CNI;
- instances and launch templates, from Karpenter.

Any load balancer, security group, interface or instance left behind stops the VPC from being deleted, and a volume
keeps costing money. [scripts/eks-down.sh](../scripts/eks-down.sh) works in an order that avoids both:
0. Delete Karpenter's IAM policy, so it can't replace the nodes being deleted, and move any subnet a zone-failure run
   left cut off back to the default ACL.
1. Delete the nodes, the node group's and then Karpenter's (by its `karpenter.sh/nodepool` tag), which stops those
   controllers. Then Karpenter's launch templates.
2. Delete the load balancers and target groups by their cluster tag.
3. Destroy the cluster. The controller adds rules to the cluster's security group that point at its own groups, and
   AWS won't delete a group something still points at. Destroying the cluster deletes that group and its rules.
4. Delete the controller's security groups and leftover network interfaces.
5. Destroy the rest.
6. Delete freed volumes tagged `storefront/cluster=storefront-eks`.

It uses AWS APIs only, so the nightly destroy runs the same script. Postgres's volumes go too, as on k3s: what
survives is its archive in S3.

## Slice 1 checked on 2026-11-21

The first `make eks-up` created all 37 resources, and every node was Ready in its zone:

- **Nodes:** one t3.medium in each of us-east-1a, 1b and 1c, on Kubernetes 1.35.9. Each allows 40 pods (the
  launch template's NodeConfig survived EKS merging in its own) and has 3,293 MiB of its 3,834 MiB allocatable.
- **Add-ons:** all five ACTIVE at the pinned versions. CoreDNS ran two replicas, on nodes in different zones, and
  every `aws-node` pod ran its NetworkPolicy agent.
- **Instance metadata:** IMDSv2 required with a hop limit of 1, and no public IPs on the nodes.
- **Storage:** a test claim got an encrypted 1 GiB gp3 volume, created through Pod Identity, tagged
  `storefront/cluster=storefront-eks`, and a pod wrote to it. So the EBS driver works with pods kept away from
  instance metadata.
- **Egress:** a pod's outbound address was the NAT gateway's.
- **NetworkPolicy:** a deny-all ingress policy blocked the next request between two pods, and removing it let
  traffic through again.

Then the nightly destroy workflow, started by hand, destroyed it in 8.5 minutes with the CI role's permissions. It
destroyed all 37 resources and deleted the test claim's volume once the nodes had freed it. Afterwards AWS had no
cluster, VPC, NAT gateway, Elastic IP, instance, tagged volume, network interface, launch template or `storefront-eks`
IAM role left. The load balancer cleanup will first run for real in slice 2, when there's a load balancer.

## Slice 2 checked on 2026-11-21

`REVISION=feat/eks-platform make eks-up` created the 46 resources. Argo CD then had every app Synced and Healthy
in 8 minutes: 54 pods across the 3 nodes, none Pending.

- **Traffic:** the controller made an internet-facing NLB on the three Terraform Elastic IPs, one per zone, with
  cross-zone load balancing on. Its targets were the two Envoy pods' IPs, on nodes in different zones, both
  healthy. `/products` answered 200 in about 0.2 s through it, and Grafana, Prometheus and Alertmanager answered on
  their sslip.io names. The NLB's security group admitted port 80 from the admin /32 and nothing else.
- **Postgres:** the primary and the replica each on an encrypted 1 GiB gp3 volume, in different zones, tagged
  `storefront/cluster=storefront-eks` for `make eks-down`.
- **Backups through Pod Identity:** EKS gave the Barman Cloud sidecar its credentials too, although Kubernetes counts
  it as an init container (a native sidecar). Continuous archiving succeeded. The first base backup was taken from
  the primary, and its WAL (segments 4 and 5) and the segment after it were in `eks/storefront-db/`.
- **NetworkPolicy:** `scripts/netpol-check.sh eks` gave every expected result. The VPC CNI's agent enforces the
  policies kube-router enforced on k3s: the database closed to everything but the app, no internet from the app,
  Prometheus scrapes allowed, `/actuator` hidden at the Gateway.
- **Memory:** pod requests were 60–71% of each node's allocatable memory, and actual use 64–73%.
- **The canary's wiring:** the Argo Rollouts Gateway API plugin controlled the HTTPRoute (stable 100, canary 0), and
  Prometheus had the recording rules the analysis queries. No canary ran, because no new image was deployed; the
  first deploy while EKS is up will run one.

The app pods restarted 3 times each at the start: they started in the same second as the database, and Flyway's
connection was refused until Postgres was up.

Then the nightly destroy workflow, started by hand from `main`, destroyed it in 14 minutes with the CI role's
permissions, in the order above:
1. the nodes (8.5 minutes);
2. the NLB and its target group;
3. the cluster;
4. the controller's two security groups. Each deleted on its first try, because destroying the cluster had already
   removed the rules pointing at them;
5. the other 37 resources;
6. both Postgres volumes.

That's all 46 resources. Afterwards AWS had no load balancer, target group, security group, network interface or
volume from the cluster left, and nothing else from slice 1's list. The `eks/` archive in S3 stayed.

## Slice 3 checked on 2026-11-25

Both clusters ran from `feat/eks-database`: k3s's database restored from its archive, then EKS's restored from
k3s's. Two fixes first: `eks-up.sh` exited silently while copying the app Secret, and the load balancer controller's
webhook certificate needed cert-manager (above).

Before the switchover the two databases had the same system identifier, and EKS had replayed to k3s's exact WAL
position (`0/70000000`), with 3,885 orders on each.

| | k3s → EKS | EKS → k3s |
|---|---|---|
| Replica caught up before the demotion | 3 s | 8 s |
| Writes stopped (demotion to promotion) | 34 s | 29 s |
| Data on both sides | identical: every row, hashed | identical |
| Base backup on the new timeline | 14 s | 18 s |
| Old primary replaying the new one's archive | 7 s | 3 s |

- **The app:** its open connections wrote again after promotion, with no restart. The old side's app logged
  read-only errors only while its database was demoted: the k3s app from 21:12:33 to 21:14:33 UTC, inside the
  21:11:54–21:14:55 window.
- **The restart:** CloudNativePG restarted the new primary's Postgres about 50 s after promoting it, which broke the
  script's first run at its last check. The script now waits for the new primary to accept connections.
- **Afterwards:** both Clusters were back to what git says (k3s primary), with no override left on either storefront
  Application.

## Slice 4 checked on 2026-11-26

`scripts/secrets-push.sh` put the six parameters in Parameter Store. Then both clusters ran from `feat/eks-secrets`:
k3s first, whose restore set the app password from the parameter, then EKS.

- **External Secrets:** the ClusterSecretStore was Valid, so authentication through Pod Identity with no `auth`
  block worked. All three ExternalSecrets were `SecretSynced`, and Argo CD had every app Synced and Healthy,
  including `secrets-config` at wave -3.
- **The shared password:** both apps were ready. The EKS one logged in to a replica of k3s's database, which proves
  the password k3s's restore set is the one External Secrets gave EKS. The apps' startup restarts were all
  "connection refused" while Postgres started, never an authentication failure.
- **Switchover with it:** k3s → EKS stopped writes for 26 s, and EKS → k3s for 29 s, with identical data each time.
  After the promotion, when CloudNativePG resets the app password from the Secret, a cart item written through the
  EKS app's API returned 201. After switching back, k3s read that row and took a new write. No override was left
  on either cluster.

