# Roadmap

Where StorefrontSLO goes after "instrumented API + threshold alerts on kind". The goal is a project
that shows the full loop: define SLOs, alert on error budget burn, deploy through a pipeline that
checks the SLO, and run the same thing on a real cloud cluster.

Each phase ends with a **Done when** check and an **Experiment** that breaks something on purpose.
The experiment is what turns the work into something you can explain in an interview.

| Phase | Theme | Main skills |
|-------|-------|-------------|
| 0 | Baseline fixes | Spring config, tests, pinned images |
| 1 | SLOs and error budgets | SLIs, recording rules, burn-rate alerts, Alertmanager, runbooks |
| 2 | Production-shaped Kubernetes | Migrations, StatefulSets/operators, probes, HPA/KEDA, PDBs, security |
| 3 | CI/CD and GitOps | GitHub Actions, promtool tests, image scanning, Argo CD, canary analysis |
| 4a | Cloud: k3s on EC2 | Terraform, EC2, self-managed Kubernetes, cost control |
| 4b | Cloud: migrate to EKS | Managed Kubernetes, pod IAM, External Secrets, RDS, zero-downtime cutover |
| 4c | Cloud: port to GKE and AKS | GCP and Azure equivalents, workload identity, cross-cloud cutover |
| 5 | Deeper reliability (stretch) | Tracing, logs, chaos engineering, resilience patterns |

Phases 1 to 3 are the core. Phase 4 costs money, so start it only after 3 works on kind.
Phase 4 starts with k3s because it's cheap and shows what a managed service does for you.
The EKS sprint then replaces those pieces one at a time.
Phase 4c ports the result to GCP and Azure, so the same system runs on all three clouds.

---

## Phase 0: Baseline fixes

Small items that later phases depend on.

- [x] **Fix the leftover property name.** `Catalog.java` schedules restocks with
      `${shop.restock-interval-ms}`, but `application.yml` defines `storefront.restock-interval-ms`.
      Spring can't resolve the placeholder, so a fresh build fails on startup.
- [x] **Add tests.** Add `@SpringBootTest` with Testcontainers Postgres for checkout: success, empty cart,
      out of stock, and payment failure. Also assert that the right `storefront_checkouts_total` series moves.
      CI in Phase 3 needs these tests.
- [x] **Pin image tags.** Replace `prom/prometheus:latest`, `grafana/grafana:latest`, and `grafana/k6:latest`
      with specific versions so the environment can be reproduced.
- [x] **Commit the Grafana dashboard** from README Step 3 as JSON. On kind, provision it through a ConfigMap
      labeled `grafana_dashboard: "1"`, which the kube-prometheus-stack sidecar picks up.
- [x] **Run the container as non-root.** Add a `USER` to the runtime stage of the Dockerfile.
      Phase 2's Pod Security settings will require it.

**Done when:** `mvn verify` passes, and a clean `docker compose up --build` serves orders and shows the
dashboard without any manual steps. **Done 2026-09-30.**

Notes from finishing it:
- Docker Engine 29 rejects the API version Testcontainers' client sends by default, so the Surefire config sets
  `api.version=1.44`.
- The checkout test suite includes a scrape test that fails if a documented metric name stops matching
  what Prometheus actually sees.

---

## Phase 1: SLOs and error budgets

This phase is what the repo is named for. The current alerts use fixed thresholds ("failure ratio > 5% for 5m"),
so they can't tell a brief blip apart from a slow drain on reliability. Replace them with SLOs and burn-rate alerts.

### 1.1 Write the SLO spec (`docs/slo.md`)

Decide what counts as a good event and a bad event before writing any PromQL.

- [x] **Spec written** in [slo.md](slo.md) (2026-10-02): checkout availability 99.5%, checkout latency 99%,
      catalog availability 99.9%, cart availability 99.9%, all over 28d. Catalog latency is deferred until it
      has a baseline. Also done: payment failure default lowered to 0.1%, and the k6 script split into
      `browse` (realistic, default) and `checkout-stress` profiles.
- [x] Add the exact latency buckets (see below) and measure a `browse` baseline.

| SLO | SLI (good / valid) | Target | Window |
|-----|--------------------|--------|--------|
| Checkout availability | Checkouts that did not fail because of us / all checkout attempts | 99.5% | 28d rolling |
| Checkout latency | `POST /orders` served in < 500ms / all `POST /orders` | 99% | 28d rolling |
| Catalog availability | `GET /products*` non-5xx / all `GET /products*` | 99.9% | 28d rolling |
| Cart availability | `/cart/**` non-5xx / all `/cart/**` | 99.9% | 28d rolling |

Things to decide and write down:

- **Bad events vs. expected outcomes.** A payment failure returns **402**, so an SLI that only counts 5xx
  would stay green through a complete payment outage. Out of stock (409) is a business outcome and should
  not count against the SLO. Payment failures are the open question. With a real provider, some declines
  are legitimate, such as an expired card. Here, `PAYMENT_FAILURE_RATE` simulates the provider being down,
  so count `payment_failed` as bad and write down why.
- **Unhandled errors bypass the business counter.** If the DB pool times out, the request becomes a 500 before
  `OrderController` increments `storefront_checkouts_total`. So the availability SLI needs both
  sources: 5xx from `http_server_requests_seconds_count{uri="/orders"}` plus `payment_failed` from the
  business counter.
- **Latency buckets.** Micrometer's default histogram has no bucket at exactly 0.5s. The closest are 0.447s
  and 0.537s. Add exact boundaries so the SLI counts real good events and doesn't interpolate:
  ```yaml
  management.metrics.distribution.slo.http.server.requests: 100ms,300ms,500ms,1s
  ```
- **Measure the baseline before picking targets, after a warm-up.** The first run on a fresh database and
  JVM in Phase 0 showed only 75% of checkouts under 0.5s. That didn't reproduce on a warm app, so
  exclude warm-up from baselines. Under real contention the checkout design does matter. Measured on
  2026-10-01, with 30 k6 users for 2 minutes after a warm-up and 150ms payment latency:

  | Checkout | p95 | p99 | max | under 0.5s |
  |----------|-----|-----|-----|------------|
  | `CHECKOUT_MODE=single-tx` (payment inside the transaction) | 0.52s | 0.78s | 2.0s | 95.6% |
  | `CHECKOUT_MODE=saga` (default since 2026-10-01) | 0.24s | 0.25s | 0.43s | 100% |

  The cause was row locks, not the connection pool (pending stayed at 0 in both). This gives Phase 1 a
  ready-made story: define the latency SLO, show single-tx burning budget at 30 users, switch to saga,
  and show the burn rate drop. Design details: [architecture/checkout.md](architecture/checkout.md).
- **Window on a lab cluster.** A kind cluster never accumulates 28 days of data. Keep 28d in the spec,
  and add a 1d dashboard view so budget consumption is visible during an afternoon of experiments.

### 1.2 Recording rules (`k8s/base/slo-rules.yaml`)

- [x] Error ratio per SLO at 5m, 30m, 1h, 2h, 6h, 1d, and 3d windows, named like
      `slo:checkout_availability:error_ratio_rate1h`.
- [x] `slo:*:error_budget_remaining` over the SLO window.
      Done 2026-10-02. The source is `prometheus/rules/slo.yml`, loaded by Compose and wrapped into
      `k8s/base/slo-rules.yaml` by `scripts/gen-k8s-rules.sh`. Unit tests are in `prometheus/tests/slo_test.yml`.
      Applied to kind on 2026-10-03 by `scripts/kind-up.sh`.
- [ ] Write them by hand first. Then generate the same thing with **Sloth** or **Pyrra** and diff the output.
      Understanding the difference is the point of the exercise.

### 1.3 Multi-window, multi-burn-rate alerts

Based on the Google SRE Workbook, "Alerting on SLOs". For a 28d window:

| Severity | Long window | Short window | Burn rate | Budget spent when it fires |
|----------|-------------|--------------|-----------|----------------------------|
| page | 1h | 5m | 14.4x | 2.1% |
| page | 6h | 30m | 6x | 5.4% |
| ticket | 1d | 2h | 3x | 10.7% |
| ticket | 3d | 6h | 1x | 10.7% |

(The Workbook's 2%/5%/10% are for a 30d window. Over 28d the same burn rates spend slightly more.)

- [x] Replace `StorefrontCheckoutFailureRateHigh` and `StorefrontCheckoutLatencyHigh` with these alerts.
      Keep the old rules in git history to compare against.
- [x] Add `runbook_url` and `slo` labels and annotations to every alert.
      Done 2026-10-02 in `prometheus/rules/slo-alerts.yml` (kind copy: `k8s/base/slo-alerts.yaml`). There are two alerts
      per SLO with one alertname, `severity=page` and `severity=ticket`, so each SLO gets one runbook. Also added
      `StorefrontApiDown`, because a dead app records no requests and the SLO alerts can't see it. Tests are in
      `prometheus/tests/slo_alerts_test.yml`. They cover a fast outage paging, the page clearing after recovery, a
      slow burn opening a ticket without paging, a healthy system staying quiet, and the scrape-down cases.
      Removing the 5m short window from the fast page makes the recovery test fail.

### 1.4 Alert delivery and runbooks

- [x] Configure Alertmanager routes: `severity=page` goes to a real receiver (Slack webhook, ntfy.sh, or email),
      and `severity=ticket` goes to a quieter channel. Add grouping and an inhibition rule so a page silences
      the matching ticket.
      Done 2026-10-02 for Compose in `alertmanager/alertmanager.yml`: Slack `#alerts-page` and `#alerts-ticket`, with
      webhook URLs in the gitignored `alertmanager/secrets/`, plus a local `alert-logger` that receives everything.
      Inhibitions: a page mutes the matching ticket, and `StorefrontApiDown` mutes all burn alerts. Verified with
      `amtool config routes test`, injected alerts (the same-SLO ticket shows `suppressed`), and a real
      `StorefrontApiDown` from stopping the API.
- [x] Slack webhooks created and the secret files filled in (manual, see `alertmanager/secrets/README.md`).
      Done 2026-10-02: workspace StorefrontSLO, channels `#alerts-page` and `#alerts-ticket`, test alert delivered.
- [x] Same Alertmanager config on kind. kube-prometheus-stack runs its own Alertmanager, so pass this file with
      `--set-file alertmanager.stringConfig=...`, mount the Slack URLs from a Secret
      (`alertmanager.alertmanagerSpec.secrets`), and deploy the logger or drop its receivers there.
- [x] Write `docs/runbooks/<alert>.md` for each alert, covering what it means, first queries to run,
      likely causes (payment provider, DB pool, stockouts, bad deploy), and how to mitigate.
      Five runbooks, one per alertname. Page and ticket share a runbook because diagnosis is the same.
      Stockouts aren't a cause: 409s are excluded from the SLI.
- [x] Add `docs/postmortem-template.md`.

### 1.5 SLO dashboard

- [x] Add a Grafana dashboard with, per SLO: current SLI, budget remaining, burn rate for each window,
      and an annotation for every alert that fired.
      Done 2026-10-02: `grafana/dashboards/slo.json` ("Storefront SLOs"). A row repeats per SLO with the SLI vs.
      objective, budget remaining (status color plus trend), burn rate now for all 7 windows, and burn rate over
      time for the page pairs (same color = same pair, dashed = short window, threshold lines at 6x and 14.4x).
      `ALERTS` annotations mark pages and tickets. A `Budget window` variable switches 28d/1d for the lab.

**Done when:** `promtool test rules` has unit tests proving each burn-rate alert fires (and stays quiet) on
synthetic series, and the SLO dashboard is committed.

**Experiment:** Run the payment outage again (`PAYMENT_FAILURE_RATE=0.3`). Record how long it takes to page
and how much budget is gone at that point. Then try `0.03`, which is a slow burn. The old threshold alert
never fires on it, but the 1d ticket alert does. Write both up using the postmortem template.

- [x] Fast burn (`0.3`): paged after 9 min, 1.54% of the 28d budget spent, page cleared 26 min after recovery.
      [Postmortem](postmortems/2026-10-02-payment-outage-fast-burn.md).
- [x] Slow burn (`0.02`, 4x; `0.03` is exactly the 6x page threshold and would flap): ticket after 9 min in the lab
      (15–16 h with real history, per the promtool scenario), never paged, and the old threshold peaked at 4.8% without
      firing. [Postmortem](postmortems/2026-10-03-payment-slow-burn.md).

---

## Phase 2: Production-shaped Kubernetes

This phase fixes the items in the README's "Known shortcuts" list and adds the controls a real workload has.

### 2.0 Bootstrap (done 2026-10-03)

`scripts/kind-up.sh` creates the cluster and deploys everything in one rerunnable step: 1 control plane plus 3
workers in fake zones, Calico, kube-prometheus-stack 91.9.0 with the shared Alertmanager config, alert logger,
dashboards, app, and SLO rules. Problems found on the way:
- etcd stalled on Docker Desktop's WSL disk (546 slow-disk warnings, 18 s apply times). The API server dropped out
  and kube-state-metrics crash-looped. Fix: `--unsafe-no-fsync` in `kind-config.yaml` (lab only). Kubernetes' own
  `KubeAPIErrorBudgetBurn` SLO alert caught it and sent a ticket.
- The chart's `alertmanager.stringConfig` is ignored unless `tplConfig: true`, and that setting would break the
  Slack templates. So the file is passed as `alertmanager.config`, and the rendered result is checked to be
  identical to `alertmanager/alertmanager.yml`.
- On kind, kube-prometheus-stack's scrapes and alerts for etcd, the scheduler, the controller manager and
  kube-proxy are turned off: kind hides those metrics, so their "Down" alerts would fire forever. Cluster `critical`
  alerts go to the ticket channel, `warning`/`info` to the logger only, and Watchdog is dropped.

### 2.1 Schema and data

- [x] Replace `ddl-auto: update` with **Flyway** migrations, and move catalog seeding into a migration.
      Seeding then runs exactly once, which removes the single-replica restriction.
      Done 2026-10-03. V1 recreates the exact Hibernate schema (from `pg_dump`), and V2 seeds the catalog with stock from a
      placeholder bound to `storefront.restock-level`. `ddl-auto: validate` now fails startup on drift (checked by
      renaming a column: `missing column [price_cents]`). On kind, 3 replicas started together on an empty database:
      one migrated, two waited on Flyway's lock and found it up to date, and there were exactly 8 products.
- [x] Move Postgres off `emptyDir`. Options:
      - A StatefulSet with a PVC teaches the primitives.
      - The **CloudNativePG** operator (recommended) teaches operators and CRDs, and ships a PodMonitor
        and a Grafana dashboard.
      Done 2026-10-04 with CloudNativePG 1.30.1 (chart 0.29.1): a `Cluster` with 2 instances (primary plus an async
      streaming standby, required anti-affinity, a 1Gi PVC each) and a hand-written PodMonitor, because the Cluster's
      `enablePodMonitor` is deprecated. The operator's dashboard is in Grafana. The app uses `storefront-db-rw` with
      the generated `storefront-db-app` Secret, so the database password is no longer in git.

      **Failover experiment** (checkout-stress, 10 VUs, primary pod deleted after 3 min):

      | | default `smartShutdownTimeout` (180s) | `smartShutdownTimeout: 15` |
      |---|---|---|
      | standby chosen | +187s | +23s |
      | new primary accepting writes | +188s | +43s |
      | back to 2 healthy instances | n/a | +78s |
      | failed requests (k6) | 4 of 10,481, all at the cutover | 2 of 9,624, all at the cutover |
      | failed checkouts | 1 | 0 |

      Deleting a pod triggers a "smart" shutdown that waits for sessions to end, but the connection pool never ends
      them, so the default always ran the full 180s before promotion. The old primary kept serving through existing
      connections meanwhile, so users barely noticed, but the cluster spent 3 minutes neither healthy nor failed over.
      With 15s, requests queued on the pool (pending connections peaked at 10) for about 20s instead of failing.
      Replication is async: a failover can lose the last moments of committed writes. Synchronous replication
      would prevent that, but with 2 instances it blocks all writes whenever the standby is down.
      Rerun with `scripts/experiments/exp3-db-failover.sh`.
- [x] **Why checkouts were slow under load on kind** (2026-10-05, checkout-stress at 10 VUs, 5 min, A/B):

      | | default | `synchronous_commit: off` |
      |---|---|---|
      | checkout p50 / p95 / p99 | 175 ms / 2.06 s / 5.3 s | 166 ms / 239 ms / 260 ms |
      | over 500ms | 11.5% | 0.7% |
      | sampled Postgres sessions waiting on WAL / row locks | 147 / 23 | 1 / 0 |

      It was not CPU: nodes were about 15% busy, the pool never queued, and GC was negligible. Docker Desktop's
      virtual disk occasionally stalls a WAL flush for seconds; transactions queue behind it, and so do the
      checkouts waiting on their row locks. The ~170 ms median is by design (the fake payment call is 150 ms).
      EBS on EKS should not show these stalls. The kind overlay now sets `synchronous_commit: "off"` (lab only, like
      etcd's `--unsafe-no-fsync`); `base/` keeps the safe default. Verified through the overlay: p95 238 ms, 1.3%
      over 500ms.
- [ ] **Unexplained rare multi-second stall.** Even without the WAL waits, one request per 5-minute run still takes
      10-15 s, and p99 varied between 260 and 844 ms across runs. The source isn't the WAL and isn't CPU; still to be
      found (candidates: the restock or reservation-sweep jobs, Calico or kube-proxy, a WSL hiccup).
      Seen again on 2026-10-06: a 5 s prober timeout with no disruption running, and k6 maxima of 12.5 s and 19.6 s.
      The exp5 HPA run also reported a *negative* minimum request duration (-0.52 s), so the clock inside the cluster
      jumped backwards. WSL is known to correct its clock in jumps. That makes clock jumps the leading suspect:
      some "stalls" may be measurement artifacts. Next step: compare app-side duration (Micrometer) with k6's for
      the same slow request, and check `chronyc`/`dmesg` for clock steps.
- [ ] **SLI blind spot found during the failover experiment.** Micrometer only creates a `status="500"` series at the
      first 500, and `increase()`/`rate()` ignore a series' first sample. So the first errors of an incident
      can be missing from every availability SLI. In the first failover run, all 4 errors were invisible to the
      SLO queries. Options to investigate: Prometheus' created-timestamp zero injection with OpenMetrics `_created`,
      or pre-registering the error series at startup.

### 2.2 Availability during change

- [x] Run 3 replicas with a `PodDisruptionBudget` (`minAvailable: 2`) and `topologySpreadConstraints` across nodes.
      Add a third node to `kind-config.yaml`.
      Done 2026-10-06. Spread is a hard rule across zones and a soft rule across nodes, with `matchLabelKeys:
      [pod-template-hash]` so each rollout spreads its own pods, and rollouts never drop below 3 (`maxSurge: 1`,
      `maxUnavailable: 0`). Found in exp4: with one node per zone, draining zone-b's only node left the
      replacement Pending, because placing it in zone a or c would put that zone 2 ahead of the empty zone b. The PDB
      kept 2 serving, so there were no errors, but capacity was reduced. Fixed with `nodeTaintsPolicy: Honor` (a
      cordoned node's zone leaves the calculation): the replacement went to zone c and was Ready in 56 s. Kubernetes
      doesn't rebalance afterwards; the next rollout does.
- [x] Replace `initialDelaySeconds` with a `startupProbe`. Done 2026-10-03 during bootstrap: on the busy kind
      cluster, startup took 60-70 s and the 40 s liveness delay killed pods 1.4 s after they logged "Started".
- [x] Set up graceful shutdown: `server.shutdown: graceful`, a short `preStop` sleep, and a matching
      `terminationGracePeriodSeconds`.
      Done 2026-10-06: a 10 s `preStop` sleep (the native `sleep` action) covers kube-proxy updating each node's
      rules, then Spring drains in-flight requests for up to 20 s, inside a 45 s grace period. Verified: deleted at
      06:10:44.6, "Commencing graceful shutdown" about 10 s later, pod gone after 13.5 s.

      **Disruption experiment** (`scripts/experiments/exp4-disruption.sh`, checkout-stress at 10 VUs, prober):

      | | before (1 replica) | after (3 replicas, PDB, zone spread, graceful shutdown) |
      |---|---|---|
      | rolling restart | 1 failed request | 0 |
      | drain of the node running the app | 24 failed (about 19 s outage) | 0 (replacement Pending 10 min, 2 pods kept serving) |
      | k6 total | 49 of 11,356 failed, 6 failed checkouts | 0 of 11,519 |
- [x] **Autoscaling.** Start with an HPA on CPU. Then use **KEDA** with a Prometheus trigger on requests/sec,
      so the service scales on the same metrics the SLOs use.
      Done 2026-10-06 with metrics-server 3.14.0 and KEDA 2.21.0. `k8s/base/autoscaling.yaml` is a ScaledObject
      targeting 25 req/s per pod with CPU at 70% as a backstop, between 3 and 6 pods. The Deployment has no
      `replicas` field. Handing the count over without a scale-down: `kubectl apply set-last-applied` with the
      replica-less manifest first, otherwise apply would reset it to 1.

      **Autoscaling experiment** (`scripts/experiments/exp5-autoscale.sh`, 60 VUs of checkout-stress for 8 min):

      | | CPU HPA (70%) | KEDA: requests + CPU backstop |
      |---|---|---|
      | scaled to | 6 (max), Ready about 90 s after load start | 6 (max), Ready about 110 s after load start |
      | first ~2.5 min checkout p95 | 0.31-0.48 s | 0.8-1.8 s |
      | steady checkout p95 (~110 req/s) | 0.23-0.26 s | 0.23-0.24 s |
      | back to 3 after load stopped | ~5 min | ~4 min |
      | failed requests | 0 of 49,015 | 0 of 47,527 |

      In both runs the CPU signal set the count. When 60 VUs arrived at once, the 3 warm pods hit about 1 core each
      (the JVM compiling newly hot code while serving a burst), so CPU asked for the max within 35 s. Request rate
      alone would have asked for 4-5. Once warm, the 6 pods ran at 30-60% of the CPU target, so about one pod was
      over-provisioned until the 5-minute scale-down window ended. Kept: request rate plus the CPU backstop, since
      the backstop covered the burst that request rate under-reacts to. The p95 gap in the first minutes is
      probably run-to-run noise, since both runs reached 6 desired replicas in about 35 s; it would need repeated
      runs to tell apart.

### 2.3 Security baseline

- [x] Label the namespace for Pod Security Admission `restricted`, and set `securityContext` to match
      (`runAsNonRoot`, `readOnlyRootFilesystem`, drop all capabilities, a `/tmp` emptyDir).
      Done 2026-10-06: `enforce`, `warn` and `audit` labels in `k8s/base/namespace.yaml`. A server-side dry run of the
      label listed the violators first: the app and the k6 Job. The CloudNativePG pods already complied. The app runs
      as UID 10001 with a read-only root and a 64Mi `/tmp` emptyDir; the k6 Job (UID 12345) and the exp4 prober set
      matching contexts. Verified: writes to `/app` fail, `/tmp` works, the app serves; a pod without a
      securityContext is rejected with `Forbidden: violates PodSecurity "restricted:latest"`; k6 runs fine.
- [x] Add NetworkPolicies: default-deny, allow API → Postgres, and allow Prometheus → API:8080.
      Note that kind's default CNI **does not enforce NetworkPolicy**. Create the cluster with
      `disableDefaultCNI: true` and install Calico or Cilium, or the policies will silently do nothing.
      Done 2026-10-06 in `k8s/base/networkpolicy.yaml`: default-deny for ingress and egress, plus DNS, load-test pods
      (labeled `app.kubernetes.io/component: loadtest`) → app:8080, Prometheus → app:8080 and db:9187, app → db:5432,
      db ↔ db on 5432/8000 (replication, status), CNPG operator → db:8000, and db → Kubernetes API on 6443/443. The
      API rule allows ports, not an IP, since the API address differs per cluster. `scripts/netpol-check.sh` tests both
      directions: before the policies, everything reached everything (an unlabeled pod reached Postgres, and the app
      reached the internet); after, every allowed path worked and every other one timed out. Prometheus' last
      scrapes, all after the policies were applied, were up. Kubelet probes kept working; one app pod had a single
      probe timeout at the moment of apply and recovered without a restart. Replication under the policies was
      verified when storefront-db-1 was rebuilt (see below): a full base backup from the primary and streaming at zero lag.
- [ ] Remove plaintext credentials from git. Use **Sealed Secrets** on kind. Phase 4 moves to External Secrets.
      Re-scoped 2026-10-06: no plaintext credentials are left in git. The database password is generated by
      CloudNativePG (2.1), and the Slack webhook URLs are gitignored and loaded from local files by kind-up.sh.
      Sealed Secrets moves to Phase 3, where Argo CD deploys from git and the Slack secret has to live there.
      Phase 3.2 (2026-10-31) didn't need it: the bootstrap script still creates the Slack Secret from local files
      before Argo CD starts, and External Secrets replaces that in 4b.
- [x] **Database instance can't rejoin after an unclean restart** (2026-10-06). After the laptop/Docker restart,
      CNPG failed over from storefront-db-1 to storefront-db-2 (timeline 3). db-1 then failed `pg_rewind` 14 times:
      "servers diverged at WAL location 0/23000000" and "could not read WAL record at 0/24000028". With async
      replication, db-1 had writes db-2 never received, and the WAL needed to rewind them was gone because there is
      no WAL archive. Fixed by rebuilding db-1 from db-2: after confirming db-2 was the primary, deleted db-1's PVC and
      pod. CNPG cloned a fresh standby in about 90 s and it streamed at zero lag. The lasting fix is a WAL archive and
      backups (object storage, Phase 4), so a diverged instance can rewind instead of being rebuilt.
- [ ] **Host memory pressure** (2026-10-06): Windows had 0.5 GiB free and 20.8 GiB of page file in use while the
      cluster ran, with WSL's own memory partly paged out. etcd logged 202 slow-request warnings in 10 minutes, and
      Linux in the nodes reported I/O stalls (`/proc/pressure/io` full avg ~6%). This is a strong candidate for the
      rare multi-second stalls. Free memory on the host, or lower the WSL limit, before trusting latency numbers.

### 2.4 Packaging and ingress

- [x] Restructure `k8s/` as **Kustomize**: a `base/` plus `overlays/kind` and later `overlays/eks`.
      Add `overlays/k3s` in Phase 4a and `overlays/eks` in Phase 4b.
      The numbered-file `kubectl apply` in the README becomes `kubectl apply -k`.
      Done 2026-10-03. `kubectl diff -k` against the running cluster showed only the new `part-of` label, the
      generated rule files are byte-identical, and applying restarted no pods. Third-party software stays on Helm
      (kube-prometheus-stack, and later CloudNativePG, KEDA and Sealed Secrets). Your own app uses Kustomize.
- [x] Replace port-forwards with ingress-nginx (or Gateway API) on kind, using `extraPortMappings`.
      Done 2026-10-06 with **Gateway API on Envoy Gateway 1.9.2**. ingress-nginx was retired in March 2026 (no further
      releases or security fixes), and the Kubernetes project recommends Gateway API. kind has no load balancer, so an
      `EnvoyProxy` pins the proxy to the control-plane node (the `ingress-ready` label) with hostPort 80 → container
      10080 (Envoy runs unprivileged, so port-80 listeners bind 10080). The Gateway only accepts routes from the
      storefront and monitoring namespaces. The app's HTTPRoute (`k8s/base/httproute.yaml`, with the hostname set
      per overlay) exposes only `/products`, `/cart` and `/orders`, so `/actuator` returns 404 from outside. Grafana,
      Prometheus and Alertmanager are on `*.localhost`. A NetworkPolicy rule admits the Envoy proxies to the app.
      Verified from the host: all routes return the right codes, and checkout works end to end through the gateway.
      The first attempt timed out and got 504s while the laptop was thrashing (0.3-0.6 GiB free, ~29-46k
      pages/s); after a Docker restart, everything passed. `scripts/netpol-check.sh` now includes the gateway checks.

**Done when:** The README's "Known shortcuts" section can be deleted.
Done 2026-10-06: the four original shortcuts are fixed. The section is replaced by "Lab-only settings and known
gaps", which lists the deliberate kind-only settings and what isn't built yet (TLS, backups/WAL archive), instead of
pretending there's nothing left.

**Experiment:** Under k6 load, run `kubectl rollout restart` and delete a node's pods. Compare checkout
error budget spent before and after the graceful shutdown and PDB changes. Ideally the after number is zero.
Done in 2.2 (`scripts/experiments/exp4-disruption.sh`): 26 failed requests before, 0 after.

---

## Phase 3: CI/CD and GitOps

### 3.1 CI (GitHub Actions)

- [x] On every PR: `mvn verify` (Testcontainers), `promtool check rules` plus `promtool test rules`,
      `kubeconform` on the rendered Kustomize output, and a lint pass (`kube-linter` or `checkov`).
      Implemented 2026-10-07 in `.github/workflows/ci.yml`, also on pushes to main and manual dispatch.
      Checks generated SLO manifests for drift, validates custom resources without skipping missing schemas,
      and lints the rendered kind overlay. Tools/actions and the CRD catalog are pinned; Java test reports
      are uploaded even after failures. Local schema/lint/drift checks passed. After launching Docker Desktop,
      `mvn verify` passed in the Java 21 Maven container (15 tests, no failures/errors/skips), and promtool
      checked all 49 rules and passed both rule-test files. The first hosted workflow run is still pending.
- [x] On main: build the image, push it to **GHCR** tagged with the git SHA, scan it with **Trivy**
      (fail on HIGH/CRITICAL), generate an SBOM, and sign it with **cosign** (keyless).
      Implemented locally 2026-10-07 in `.github/workflows/release.yml`, gated on successful main CI.
      Publishes SHA tags, signs/attests the registry digest, and promotes it through a Git commit.
      Local Trivy scan of the Spring Boot 3.3.4 image found 42 HIGH/CRITICAL Java dependency findings, which
      blocked publication. Cleared 2026-10-12 by the Spring Boot 4.1.1 upgrade (see delivery.md): 0 findings
      locally, 15/15 integration tests passing. No vulnerabilities are waived.
      First hosted release 2026-10-12 (run 38318364911), after bumping cosign-installer to v4.1.2 for
      cosign 3's bundle format. Signature verified with `cosign verify` against the release.yml identity.
      Setup and verification: [delivery.md](delivery.md).
- [x] **Smoke test in CI:** create a kind cluster (`helm/kind-action`), deploy, and run a 2-minute k6 test whose
      `thresholds` mirror the SLOs (`http_req_failed<0.005`, `p(99)<500` on checkout). The pipeline fails
      when the SLO would.
      Implemented locally in CI with a disposable `overlays/ci`, 30-second warm-up and a two-minute k6 run.
      Checkout 402/5xx/transport errors are explicitly bad, and the deterministic fixture also requires 201.
      Local smoke passed: 516 checkouts, 0 failed requests, checkout p99 233 ms. CI's ephemeral Postgres
      uses `synchronous_commit=off`, matching kind's virtual-disk workaround; the same gate correctly failed
      with synchronous commits (p99 765 ms). Bootstrap reruns restart the app after database readiness so
      Flyway recreates the schema if the disposable database has changed. Hosted execution still pending.
      Negative test: 65 payment failures (402), generic HTTP failure rate 0%, checkout error ratio 100%.
      The checkout availability threshold rejected the Job as intended.

### 3.2 GitOps

- [x] Install **Argo CD** on the cluster to sync `overlays/kind` from this repo. CI then updates the image tag
      in the overlay instead of running `kubectl`.
      Done 2026-10-12 with the first release: Argo CD syncs the registry-backed `overlays/kind-gitops` (and
      `overlays/k3s` in 4a) and Release writes the signed digest there. It ignores KEDA-owned replicas and
      self-heals without pruning.
- [x] Manage kube-prometheus-stack and CloudNativePG as Argo CD Applications too
      (app-of-apps), so the whole cluster can be rebuilt from git.
      Done 2026-10-31: `k8s/platform` is a Helm chart that renders one Application per add-on (monitoring, the
      operators, Envoy Gateway, blackbox-exporter, the cluster's own manifests in `k8s/cluster`) plus the storefront,
      ordered with sync waves. `kind-up.sh` and `k3s-up.sh` now only make the cluster and its Secrets, then
      `argocd-up.sh` creates the root Application. Verified by deleting kind and rebuilding it unattended (37 min,
      mostly image pulls). Getting there took a stricter Application health check, server-side diff, and longer
      leader leases on kind's control plane (`docs/delivery.md`). Not yet run on k3s.

### 3.3 Progressive delivery (capstone)

- [x] Replace the Deployment with an **Argo Rollouts** `Rollout` using canary steps (20% → 50% → 100%).
      Done 2026-10-31 (`k8s/base/rollout.yaml`): the Rollout runs the Deployment's template (`workloadRef`), and
      the Gateway API plugin splits traffic on the HTTPRoute. Five minutes per step.
- [x] Add an `AnalysisTemplate` that queries the Phase 1 SLI recording rules for the canary pods only,
      and aborts if the error ratio or burn rate goes over budget.
      Done 2026-10-31: per-version recording rules (`prometheus/rules/canary.yml`, promtool-tested) from a PodMonitor
      that keeps each pod's `rollouts-pod-template-hash`. Aborts above a burn rate of 6. Counts 5xx only, not payment
      declines. Fails safe: no verdict needs a scraped canary pod, and a blind check aborts after 4 minutes.
      Details and what took a few tries: [delivery.md](delivery.md#canary-releases).
- [x] Compare the canary with stable over the same minutes, so a database outage during a canary doesn't fail a
      good release (seen in the experiment's first attempt).
      Done 2026-11-07: the canary aborts only if it burns more than 6 faster than stable and the difference is beyond
      chance (a two-proportion z-test, z > 3). A burn rate over 6 without that pauses the Rollout instead. On k3s, a
      Postgres outage during a canary paused it 80 seconds in, with no abort, and it was promoted after resuming
      ([delivery.md](delivery.md#experiment-a-database-outage-during-a-canary-2026-11-07-k3s)).

**Done when:** A merge to main reaches the cluster without anyone running `kubectl`.

**Experiment:** Add a `BUG_MODE` flag that makes a build fail 10% of checkouts with a 500, and ship it.
Argo Rollouts should catch it at 20% and roll back automatically, and the budget spent should be a fraction
of what a full rollout would have cost. This single demo covers SLOs, Kubernetes, and CI/CD together.

Done 2026-10-31 on kind: aborted at 20% after 4 min 16 s (burn rate 21.7). 8.5 failed checkouts, 0.05% of the
28-day budget, against ~53 for the same minutes at 100% and ~377 (2.1%) before the fast-burn page would have
fired. The first attempt promoted the bad release, because the analysis passed when an overloaded cluster stopped
reporting the canary's metrics; it fails safe now. [delivery.md](delivery.md#experiment-a-bad-release-2026-10-31-kind)

---

## Phase 4a: Cloud on k3s (EC2)

Run the system on a real cloud cluster that you operate yourself. k3s on EC2 costs about a third of EKS,
and it makes you handle the parts EKS later takes over: the control plane, node identity, and storage.
Keep a written list of each piece you had to run yourself, because Phase 4b is structured around that list.

Built 2026-10-12, first applied 2026-10-24, and in use since. How to run it, the cost, and the "what I had to run
myself" list are in [docs/k3s.md](k3s.md).

- [x] **Terraform foundation.** State in S3 with locking. Modules for a VPC, security groups, and EC2 instances:
      1 k3s server and 2 agents (t3.medium; the server is a t3.large since 2026-11-11), installed through
      `user_data`. Use **SSM Session Manager** instead of SSH so port 22 stays closed. Expose the Kubernetes API only to your IP, or reach it
      through an SSM port-forward.
      Built: `terraform/aws/bootstrap` (state bucket with S3-native locking, no DynamoDB) and `terraform/aws/k3s`
      (one public subnet per zone, no NAT gateway, Amazon Linux 2023, k3s v1.34.12). The API and port 80 are open to
      your IP only (`make up` detects it), and SSH is closed. The server has an Elastic IP so the experiment's
      stop/start doesn't invalidate its certificate.
- [x] **Images.** Pull from **GHCR**, which Phase 3 already publishes to. Using GHCR avoids setting up the ECR
      credential provider on self-managed nodes.
      Unblocked 2026-10-12: the first signed image (`sha256:0769ce23…`) is published, promoted into
      `overlays/k3s` by `scripts/promote-image.sh`, and pullable anonymously, so k3s needs no pull secret.
      k3s has pulled every release since, most recently the 2026-11-07 apt fix (CVE-2026-109518).
- [x] **Built-in k3s components.** k3s ships with Traefik, ServiceLB, and local-path storage. Decide whether
      to keep Traefik or disable it and install ingress-nginx for parity with kind. Also note that k3s
      **does** enforce NetworkPolicy through its embedded kube-router, unlike kind, so re-test the Phase 2 policies.
      Decided: Traefik and k3s's metrics-server are disabled. Envoy Gateway and the metrics-server chart come from
      the same Argo CD platform as kind (`k8s/platform`) (ingress-nginx was retired in March 2026). ServiceLB and
      local-path stay. Nodes get zone labels from user_data: the API's zone spread uses `DoNotSchedule`, so without
      them no API pod would schedule. NetworkPolicy re-tested 2026-10-29 (`scripts/netpol-check.sh k3s`): same
      results as on kind once a pod runs, but kube-router leaves a new pod's egress open for its first 0.3-0.9 s.
- [x] **Database.** Run CloudNativePG on local-path storage, with backups to S3 through the operator's
      barman integration. Data on a node's disk is the weak point here, and fixing it is part of Phase 4b.
      Built with the **Barman Cloud plugin** (+ cert-manager), not the in-tree `barmanObjectStore`, which is
      deprecated and removed in CNPG 1.31: WAL archiving plus a daily base backup (`k8s/overlays/k3s/backups.yaml`).
      The existing egress rule for the database already allows HTTPS to S3. The WAL archive is also the lasting
      fix for the 2.1 pg_rewind failure.
      Since 2026-11-05 the data also outlives `make down`. The bucket moved to `terraform/aws/bootstrap`, and a new
      database restores from the previous one's archive (`k8s/overlays/k3s-restore`, [k3s.md](k3s.md#keeping-the-data)).
      Verified 2026-11-07: 10 test orders survived a nightly destroy and came back identical on the next `make up`.
- [x] **AWS access from pods.** Self-managed nodes have no per-pod identity. Every pod can reach the node role
      through IMDS. Set the IMDS hop limit to 1 so pods can't use it, and keep **Sealed Secrets** from
      Phase 2 for DB credentials. Write down the limitation, because it's the main reason to move to EKS.
      Built: IMDSv2 required, hop limit 1. Sealed Secrets was never needed: CNPG generates the DB password. The
      limitation shows up in the backups instead: a static IAM access key, scoped to one bucket, in a Secret
      created by `make up` (see `terraform/aws/k3s/backups.tf`). The node roles can read only the join token, and
      only the server can publish the kubeconfig. Configured, but not yet tested from inside a pod.
- [x] **Delivery.** Add `overlays/k3s` and point Argo CD at it. GitHub Actions deploys to AWS through
      **OIDC**, so no long-lived access keys are stored.
      Built: `k8s/overlays/k3s`, synced by Argo CD (`k8s/platform/values-k3s.yaml`, `scripts/argocd-up.sh k3s`). Argo
      CD pulls from git, so Actions never needs cluster credentials. Actions uses AWS (through OIDC, role scoped to
      main) only for the nightly destroy.
      Verified 2026-11-07: a merge reached k3s as a canary (20%, 50%, then promoted after the analysis passed), with
      no `kubectl`.
- [x] **Observability.** Run the same kube-prometheus-stack, SLO rules, and dashboards as on kind.
      Add node-exporter alerts for disk and memory, since you now own the nodes.
      Built: same chart and values as kind (since 2026-10-31 through Argo CD, `k8s/platform`), and
      `k8s/monitoring/node-alerts.yaml` (severity ticket, runbook `docs/runbooks/NodeResources.md`).
      Prometheus is an emptyDir, so a curated subset (SLO results, latency, nodes, archiving) is remote-written
      to Grafana Cloud's free tier to outlive `make down` (`k8s/platform/files/kps-remote-write.yaml`).
      Checked 2026-11-07 from Prometheus's own counters: about 900 series at 24 samples/s, 3 s behind, and no failed
      samples after startup. The token in `grafana-cloud.env` can only write, so reading the data back needs a
      second token with `metrics:read`.
- [x] **Cost guardrails.** An AWS Budget alert, `make up` / `make down` targets, and a nightly scheduled
      `terraform destroy`.
      Built: budget in bootstrap (whole account, 50/80/100% plus forecast), `Makefile`, and
      `.github/workflows/k3s-nightly-destroy.yml` (07:00 UTC, needs the `AWS_K3S_ROLE_ARN` repository variable).
      `make keep HOURS=72` skips it for a soak run (capped at 7 days). Run plan and costs: docs/k3s.md.
      Bootstrap applied and the workflow verified 2026-10-12 (run 38356617495, a no-op destroy). The first
      run failed AssumeRoleWithWebIdentity: this repo's OIDC tokens use GitHub's immutable subject
      (`repo:owner@id/repo@id:...`), so the trust policy now matches that instead of the plain repo name.
      From 2026-10-31 to 2026-11-06 every nightly destroy removed everything but the backup bucket, then failed: the
      CI role couldn't delete the bucket's encryption setting (403). With the bucket in `terraform/aws/bootstrap`
      the destroy no longer touches it. It succeeded on 2026-11-07, and the CI role can now only read the bucket.
- [x] **Resource spiral (2026-11-06): explained, fixed, and checked during a canary.** 20 minutes after
      `make up`, the server node ran out of memory and thrashed instead of killing a pod. The API server and the
      kubelet, one process in k3s, stopped answering for good at 00:19 UTC. `scaleDown: progressively` then scaled
      the old Deployment up to stand in for the Rollout's unready pods, putting more JVMs on that node. The agents
      were fine, so the first guess here was wrong. Explained on 2026-11-08 from Grafana Cloud's copy of the metrics:
      [postmortem](postmortems/2026-11-06-k3s-server-memory-thrash.md). Fixed: `scaleDown: never`, with Argo CD now
      enforcing the Deployment's 0 replicas; memory reserved for the k3s process on the server; and a memory
      eviction threshold on every node (k3s's kubelet had none). Three open actions from the 2026-10-29 postmortem
      mattered again: the only CoreDNS ran on the server, alerts had no external dead man's switch, and workloads
      still share the server.
      Checked on 2026-11-11:
      - The thresholds and the reservation were in place, nothing was Pending or evicted, and the Deployment stayed
        at 0.
      - The k3s process used 1.9 GiB, not the 1 GiB first reserved, and left the 4 GiB server under 800 MiB free
        with no load.
      - Argo CD's application controller used about 500 MiB there with no memory request, so the scheduler didn't
        count it.

      So the server is now a t3.large (8 GiB) with 2.5 GiB reserved, and Argo CD's pods have memory requests
      (`scripts/argocd-up.sh`). The API pods still spread over three zones.
      Checked on the t3.large, also on 2026-11-11:
      - allocatable memory was 4960 MiB of 7820, and 3712 MiB was free after startup (the 4 GiB server had
        509-800 MiB);
      - k3s's resident memory was 1678 MiB, the same as on the 4 GiB server. Its working set was 2686 MiB, above
        the reservation, but the extra is file cache the kernel gives back under pressure;
      - Argo CD's pods had their requests, and the application controller went to an agent;
      - nothing was Pending or evicted, and one API pod ran in each zone.

      Checked during a canary on 2026-11-12 (20%, then 50%, then promoted; the analysis passed), sampled every
      minute:
      - the server had 2808-2881 MiB free;
      - k3s's resident memory stayed at 1776-2134 MiB, under the 2.5 GiB reserved;
      - nothing was Pending or evicted, and the Deployment stayed at 0.
- [x] **Prometheus operator started before its CRD (2026-11-12): fixed and checked.** The operator checks which
      CRDs are served once, at startup. It started 4 s before the Prometheus CRD was, ran no Prometheus controller,
      and `make up` waited 30 minutes for a Prometheus nothing would start. Deleting the operator's pod unblocked it.
      Fixed: the operator, Prometheus and Alertmanager sync one wave after the CRDs
      (`k8s/monitoring/kps-values.yaml`). Argo CD's built-in CRD health check makes that wave wait until they're
      served. A first version also added a CRD health check to `argocd-cm`, wrongly thinking Argo CD had none.
      Checked on 2026-11-20: the CRD was served at 20:09:36 UTC and the operator started at 20:10:44, with its
      Prometheus controller running. Every app was Synced and Healthy 8 minutes after Argo CD started, with no help.
- [x] **A DONE backup that couldn't be restored (2026-11-12): fixed and checked.** The 03:00
      base backup was marked DONE, but its last WAL segment wasn't in S3, and the restore failed with "WAL ends
      before end of online backup" until that backup was hidden by hand. Restoring the 23:25 backup lost nothing (the
      newest order was from 11-08). The next night's backup was the same.

      The cause, from the backup labels in `backup.info`: both 03:00 backups ran on the standby, CloudNativePG's
      default; the ones taken at cluster creation ran on the primary, before the standby existed. A standby can't
      switch WAL, so the backup ended inside the segment the primary was still writing. The database was idle, so
      that segment was never closed and archived, and the nightly destroy came first. The archiver was fine: it had
      nothing to archive, which is why its counts didn't move. A first guess blamed a stalled archiver. Fixed:
      - the daily backup runs on the primary (`target: primary` in `k8s/overlays/k3s/backups.yaml`), whose
        `pg_backup_stop` closes the segment;
      - `make up` sets aside any backup missing WAL, and stops if none is complete ([k3s.md](k3s.md#keeping-the-data));
      - alert `PostgresWalArchivingStuck` fires when a closed segment waits 15 minutes to be archived, with a
        [runbook](runbooks/PostgresWalArchivingStuck.md). It covers a failing or hung archiver, not this;
      - Grafana Cloud now gets the waiting-WAL count and the sidecar's restarts.

      Checked on 2026-11-20 and 11-21:
      - `make up` set aside 20261113T030001 and restored the 22:29 backup. All 3885 orders were back;
      - the alert's rule was loaded, and its metric reached Grafana Cloud;
      - the 03:00 UTC backup (20261121T030002) ran on the primary (`BACKUP FROM: primary`) after 6.5 idle hours.
        Its one segment, 67, and its history file reached S3 1.3 s after it ended;
      - no WAL waited to be archived all evening, and the alert never fired.

**Done when:** `make up` goes from an empty account to a working storefront with SLO dashboards and alerts,
`make down` returns the account to $0 per day, and the "what I had to run myself" list is written.

Done 2026-11-07. The one exception to $0 per day is on purpose: the backup bucket stays so the database survives
`make down`, at under a cent a month.

**Experiment:** Stop the k3s server instance while k6 runs. Workloads keep serving, but nothing can be scheduled,
scaled, or rolled out. Measure the budget spent, then compare it with killing an agent node.
Losing a single control-plane node is the strongest argument for Phase 4b.
Done 2026-10-29, with a backup restore drill (58 s, data identical at the restore point). Stopping the server was a
total outage, not only lost scheduling: it also ran the Postgres primary, CoreDNS and Alertmanager. Stopping an
agent overloaded the server once its pods were evicted. Neither paged, because the checkout SLI recorded no
failures. See [docs/k3s.md](k3s.md#experiment-stop-the-control-plane-then-an-agent) and the two postmortems.

---

## Phase 4b: Migrate to EKS (later sprint)

Move from k3s to EKS without spending the error budget. Work through the Phase 4a list and replace
each self-managed piece with the managed equivalent.

| Ran it yourself on k3s | Managed on EKS |
|------------------------|----------------|
| Single k3s server | EKS control plane (multi-AZ, $0.10/hr) |
| EC2 agents in Terraform | **Managed node group**, one node per zone. Karpenter later, for the zone-failure experiment. |
| Zone labels from user_data | Set by the cloud provider |
| A static IAM access key for backups | **EKS Pod Identity**, one role per workload |
| Secrets created by `make up` from local files | **External Secrets Operator** + Parameter Store (free, unlike Secrets Manager) |
| ServiceLB in front of Envoy Gateway | **AWS Load Balancer Controller**: a Network Load Balancer in front of the same Envoy Gateway |
| local-path storage | **EBS CSI driver** with gp3 volumes |
| CloudNativePG on node disk | **CloudNativePG on EBS**. RDS later, as a write-up or experiment. |
| One CoreDNS replica, on the server | EKS's CoreDNS add-on: two replicas on different nodes |
| NetworkPolicy by kube-router | NetworkPolicy by the VPC CNI's node agent |
| GHCR | ECR, now that pod and node identity make it easy (later; GHCR works on EKS) |

Decided on 2026-11-21:
- **Database:** CloudNativePG on EBS, because it keeps the backups, restore drill and alerts. RDS can't load a
  CloudNativePG backup (physical files), so it would need logical replication or a dump for the cutover.
- **Nodes:** a managed node group.
- **Network:** private subnets behind one NAT gateway, in the cluster's own VPC.
- **Kubernetes:** 1.35, because 1.34 leaves EKS standard support on 2026-12-01.
- **Domain:** chosen at the cutover.

Details are in [eks.md](eks.md).

- [x] **Slice 1, the cluster** (`terraform/aws/eks`, `make eks-up` / `make eks-down`, the nightly destroy): VPC,
      EKS 1.35, 3 × t3.medium, VPC CNI with prefix delegation and NetworkPolicy, CoreDNS, kube-proxy, Pod Identity
      agent, EBS CSI driver. Checked on 2026-11-21 ([eks.md](eks.md#slice-1-checked-on-2026-11-21)):
      - 40 pods and 3,293 MiB allocatable per node, and two CoreDNS replicas in different zones;
      - an EBS volume through Pod Identity, egress through the NAT, and NetworkPolicy enforced;
      - the nightly destroy removed all 37 resources and the test volume in 8.5 minutes.
- [x] **Slice 2, the platform:** Argo CD and `k8s/platform` on EKS (`values-eks.yaml`), with:
      - the AWS Load Balancer Controller putting a Network Load Balancer on three Elastic IPs in front of the same
        Envoy Gateway;
      - a default gp3 StorageClass;
      - `overlays/eks` as patches on the k3s overlay: backups through Pod Identity to `eks/` in the bucket. The diff
        between the two overlays is itself documentation of what changed.

      Checked on 2026-11-21 ([eks.md](eks.md#slice-2-checked-on-2026-11-21)):
      - every app Synced and Healthy in 8 minutes, and nothing Pending;
      - the storefront through the NLB, open to the admin IP only;
      - WAL and a base backup in `eks/` through Pod Identity;
      - `netpol-check.sh eks` as expected.

      - the nightly destroy removed all 46 resources in 14 minutes, along with the load balancer, the controller's
        security groups and the Postgres volumes.
      [eks.md](eks.md#the-platform-slice-2) has the settings.
- [x] **Slice 3, the database:** the EKS database as a CloudNativePG replica of the k3s database, through their S3
      archives (a distributed topology). Then a switchover rehearsal there and back, with `scripts/db-switchover.sh`:
      - demote k3s;
      - promote EKS with the demotion token;
      - compare every row;
      - check that k3s follows EKS.

      Checked on 2026-11-25 ([eks.md](eks.md#slice-3-checked-on-2026-11-25)):
      - writes stopped for 34 s from k3s to EKS, and 29 s back;
      - identical data on both sides each time;
      - the old primary followed the new one within 7 s.
- [x] **Slice 4, secrets:** Parameter Store as the one source. External Secrets makes the Secrets on EKS through
      Pod Identity; `make up` reads the same values for k3s. `scripts/secrets-push.sh` puts them there.

      Checked on 2026-11-26 ([eks.md](eks.md#slice-4-checked-on-2026-11-26)):
      - External Secrets authenticated through Pod Identity, and all three Secrets synced;
      - both apps logged in with the one password;
      - the EKS app wrote after promotion, and k3s read that row after switching back.
- [ ] **RDS** as a separate write-up or experiment, after the cutover.
- [ ] **Slice 5, the cutover:** database first, then traffic. After a switchover the old cluster's database
      replays WAL and can't take writes, and the two VPCs aren't connected, so today the old side's app can only
      read (found in slice 3). So both apps must write to whichever database is the primary:
      - **VPC peering** between the k3s VPC (10.40.0.0/16) and EKS's (10.50.0.0/16), with security group rules
        and a NetworkPolicy exception for Postgres on 5432 only;
      - **one address for "the primary"**, used by both apps instead of their own `storefront-db-rw`: an internal
        load balancer in front of each cluster's primary, and a Service on each cluster that
        `scripts/db-switchover.sh` repoints when it switches;
      - then **the cutover**: switch the database to EKS (about 30 s of failed writes, measured in slice 3),
        then move traffic through weighted DNS (Route 53, 10% → 50% → 100%) while both clusters' SLO dashboards
        are watched. Writes from k3s cross the peering while traffic is split; the dashboards show the latency
        that adds;
      - **the domain:** `storefront-slo.click`, registered in Route 53 on 2026-11-28 ($3/year; the hosted zone is
        $0.50/month).

      Checked on 2026-11-28: the peering stack, the database's internal NLB and the k3s app's
      `storefront-db-primary` alias ([eks.md](eks.md#the-cutover-slice-5)). After a switchover to EKS the k3s app
      wrote to EKS's database; writes stopped for 34-44 s per switchover.

      The traffic ramp ([eks.md](eks.md#the-traffic-ramp)): a weighted A record per cluster on the domain, each
      owned by its cluster's Terraform stack, and `make ramp`. The ramp holds each step for 10 minutes and rolls
      back to k3s on a page from either cluster. It and `db-switchover.sh` refuse to run in the wrong order.
      Checked on 2026-11-30: 10% → 50% → 100% under k6, with no pages, no failed or slow checkouts, and no budget
      spent on either cluster. EKS's mean share was 8.6% at 10% and 46.6% at 50%. Then the rollback: traffic back
      to k3s, and the database after it (writes stopped for 46 s, identical data).

      This replaces the earlier plan, which shifted traffic with weighted DNS while each app wrote only to its own
      database.
- [ ] Tear down the k3s environment only after a full day on EKS without burn-rate alerts.

**Done when:** Traffic is fully on EKS, the k3s Terraform is removed (or kept as a documented alternative), and the
cutover has a written postmortem-style review, including how much budget it spent.

**Experiment:** Terminate a node, or all nodes in one AZ, while k6 runs. Check whether topology spread, the PDB,
and Karpenter hold the availability SLO without manual steps. Then compare with the Phase 4a control-plane outage.

---

## Phase 4c: Port to GKE and AKS

Run the same system on GCP and Azure. Phases 4a and 4b already covered the hard lessons (owning a control plane,
a cutover with a budget). This phase is about mapping each building block to the other two clouds. Don't repeat
the k3s step: go straight to the managed service on each cloud.

| Concern | AWS (4b) | GCP | Azure |
|---------|----------|-----|-------|
| Managed Kubernetes | EKS | **GKE**: Autopilot vs. Standard. Write up the trade-off. | **AKS** (free-tier control plane) |
| Pod identity | EKS Pod Identity | Workload Identity Federation for GKE | Entra Workload ID |
| Secrets (External Secrets Operator) | Secrets Manager | Secret Manager | Key Vault |
| Gateway API | AWS Load Balancer Controller | GKE Gateway controller | Application Gateway for Containers |
| Postgres | RDS | Cloud SQL | Azure Database for PostgreSQL Flexible Server |
| CNPG backups / object storage | S3 | GCS | Blob Storage |
| Registry | ECR | Artifact Registry | ACR |
| CI auth (GitHub OIDC) | IAM role | Workload Identity Federation | Federated credential on an app registration |
| Terraform state | S3 | GCS bucket | Storage account container |

- [ ] **Terraform per cloud.** Add `terraform/gcp` and `terraform/azure` with the same shape as the AWS
      modules: network, cluster, database, registry, identity. Keep each cloud's state in its own backend.
- [ ] **Overlays.** Add `overlays/gke` and `overlays/aks` as patches on the same base. Comparing them with
      `overlays/eks` documents what is actually cloud-specific. Most of it should be identity, storage class,
      and Gateway class.
- [ ] **Gateway API.** Decide per cloud whether to keep Envoy Gateway (portable, same as kind) or use the native
      Gateway controller. Record what each one gives up.
- [ ] **Identity.** One identity per workload on each cloud, with no keys or connection strings in Secrets
      that ESO didn't fetch. GitHub Actions deploys to all three through OIDC.
- [ ] **Delivery.** One Argo CD instance managing all clusters, or one per cluster. Pick one and write down why.
- [ ] **Observability.** Same kube-prometheus-stack, SLO rules, and dashboards on every cluster. Add a `cloud`
      external label so the dashboards can compare clusters side by side.
- [ ] **Cost guardrails.** A budget alert in each cloud (GCP Billing budget, Azure Cost Management budget), and
      `make up CLOUD=gcp|azure` / `make down CLOUD=...` with the same nightly destroy as 4a. Use the
      new-account credits, and open each account just before its sprint, because the credits expire.

**Done when:** `make up CLOUD=gcp` and `make up CLOUD=azure` each go from an empty account to a working storefront
with SLO dashboards and burn-rate alerts, `make down` returns each account to $0 per day, and a comparison
table records, per cloud: cost per hour, time for `make up`, lines of overlay diff, and the setup steps that
took the longest.

**Experiment:** Cross-cloud cutover. Move traffic from EKS to GKE (or AKS) with the same weighted-DNS steps as 4b,
restoring the database from the cross-cloud backup. Measure the budget spent and compare with the 4b cutover.
Then repeat the 4b zone-failure test on the new cluster and compare recovery times.

---

## Phase 5: Deeper reliability (stretch)

Pick items based on interest.

- **Tracing:** Micrometer Tracing → OpenTelemetry Collector → Tempo. Enable **exemplars** so a point on the
  checkout latency histogram links to the trace that caused it.
- **Logs:** Structured JSON logs with trace IDs, shipped to Loki. Wire up one-click navigation from dashboard
  to trace to logs.
- ~~**Fix the deliberate design flaw.**~~ Done early, on 2026-10-01: `CHECKOUT_MODE=saga` reserves, charges,
  then settles or compensates. The old path is kept as `single-tx` for comparison. See Phase 1.1 for the numbers.
- **Resilience:** Resilience4j timeouts, retries with backoff, and a circuit breaker on the payment client,
  each measured against the SLOs.
- **Chaos engineering:** Replace the manual `set env` experiments with **Chaos Mesh** experiments (pod kill,
  network latency to Postgres, CPU stress) stored in git, and run a written game day.
- **Synthetic probing:** blackbox-exporter probing through the ingress, as an outside-in availability SLI
  to compare with the server-side one. Started 2026-10-30, after the k3s node stops showed the SLIs recording 1% of
  an outage: blackbox-exporter fetches a product through the Gateway every 15 s and `StorefrontProbeFailing` pages
  on it (kind and k3s). Still to do: probe from outside the cluster, and make it an SLI.

---

## Open decisions

| Decision | Options | Leaning |
|----------|---------|---------|
| Postgres on Kubernetes | StatefulSet vs. CloudNativePG | CloudNativePG |
| Manifest packaging | Kustomize vs. Helm chart | Kustomize (optionally a Helm chart later) |
| SLO tooling | Hand-written vs. Sloth vs. Pyrra | Hand-write first, then adopt Pyrra for its UI |
| GitOps | Argo CD vs. Flux | Argo CD (pairs with Argo Rollouts) |
| Cloud cluster | EKS vs. k3s on EC2 | **Decided:** k3s first (4a), migrate to EKS later (4b) |
| Cloud database on EKS | RDS vs. CloudNativePG on EBS | **Decided:** CloudNativePG on EBS (the cutover replays the k3s archive). RDS later, as a contrast |
| EKS nodes | Managed node group vs. Karpenter vs. Auto Mode | **Decided:** managed node group; Karpenter later |
| EKS network | Public subnets vs. private subnets with NAT | **Decided:** private subnets, one NAT gateway |
| Multi-cloud | Repeat 4a/4b on each cloud vs. go deep on AWS, then port | **Decided:** go deep on AWS (4a, 4b), then port to GKE and AKS (4c) |
| GKE mode | Autopilot vs. Standard | Open: Autopilot is less to run, Standard is closer to EKS/AKS |
| Argo CD topology | One hub managing all clusters vs. one per cluster | Open |
