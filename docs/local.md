# Running it locally

Two ways to run the storefront on a laptop, both free:

- **Docker Compose:** the app, Postgres, Prometheus, Alertmanager and Grafana. Start here, and use it for the
  [experiments](#experiments).
- **kind:** a 4-node Kubernetes cluster that Argo CD fills from GitHub, with the same platform as the cloud clusters.

For AWS, see [eks.md](eks.md) and [k3s.md](k3s.md).

## Docker Compose

```bash
docker compose up --build
curl localhost:8080/products
curl -X POST localhost:8080/cart/items -H 'Content-Type: application/json' \
  -d '{"cartId":"c1","productId":1,"quantity":2}'
curl -X POST localhost:8080/orders -H 'Content-Type: application/json' -d '{"cartId":"c1"}'
curl -s localhost:8080/actuator/prometheus | grep storefront_
```

| URL | What |
|-----|------|
| http://localhost:8080/products | the API |
| http://localhost:3000 | Grafana (admin/admin), with the **Storefront API** and **Storefront SLOs** dashboards |
| http://localhost:9090 | Prometheus |
| http://localhost:9093 | Alertmanager |

Put traffic on it, and follow the alerts without Slack:

```bash
docker compose --profile load run --rm k6
docker compose logs -f alert-logger
```

- **Budget window:** set it to `1d` on the SLO dashboard. A laptop never collects 28 days of data.
- **Slack:** Alertmanager sends `severity=page` to `#alerts-page` and `severity=ticket` to `#alerts-ticket`
  ([setup](../alertmanager/secrets/README.md)). Every notification also goes to the local alert logger.
- **Editing a dashboard on Windows:** run `docker compose restart grafana` afterwards. File changes don't reach the
  container through the bind mount.
- **The schema** comes from the Flyway migrations in `app/src/main/resources/db/migration`, which also seed the catalog.
  Hibernate only validates it. `docker compose down` removes the database, and the next `up` starts empty.

## API

| Method | Path | Body |
|--------|------|------|
| GET | /products | |
| GET | /products/{id} | |
| POST | /cart/items | `{"cartId","productId","quantity"}` |
| GET | /cart/{cartId} | |
| POST | /orders | `{"cartId"}` (201 paid, 402 payment failed, 409 out of stock) |

## Metrics

Spring Boot provides `http_server_requests_seconds_*` (by `uri`, `method` and `status`), and the JVM and HikariCP pool
metrics. The app adds its own
([StorefrontMetrics.java](../app/src/main/java/com/example/storefront/metrics/StorefrontMetrics.java)):

| Prometheus name | Type | Labels |
|-----------------|------|--------|
| `storefront_checkouts_total` | counter | `status`: success, payment_failed, out_of_stock |
| `storefront_cart_items_added_total` | counter | |
| `storefront_order_value_dollars_sum/_count` | summary | |
| `storefront_payment_duration_seconds_bucket` | histogram | `outcome` |
| `storefront_reservations_expired_total` | counter | |

Some queries to start with:

| Panel | PromQL |
|-------|--------|
| Requests/sec by endpoint | `sum by (uri) (rate(http_server_requests_seconds_count{application="storefront-api"}[1m]))` |
| p95 checkout latency | `histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{uri="/orders",method="POST"}[5m])))` |
| Checkout outcomes/sec | `sum by (status) (rate(storefront_checkouts_total[1m]))` |
| p95 payment latency | `histogram_quantile(0.95, sum by (le) (rate(storefront_payment_duration_seconds_bucket[5m])))` |
| DB pool active / pending | `hikaricp_connections_active` and `hikaricp_connections_pending` |

## kind

You need `kind` and `kubectl` (`winget install Kubernetes.kind Kubernetes.kubectl` on Windows), and about 9 GB of memory
for Docker. On Docker Desktop with WSL 2, that's `[wsl2]` / `memory=9GB` in `%USERPROFILE%\.wslconfig`, then
`wsl --shutdown` and restart Docker Desktop. Stop the Compose stack first (`docker compose down`).

```bash
bash scripts/kind-up.sh
```

The script is safe to rerun. It creates the cluster ([k8s/kind-config.yaml](../k8s/kind-config.yaml): one control plane
and three workers in fake zones a, b and c), installs Calico, because kind's default network plugin doesn't enforce
NetworkPolicy, loads the Slack secret, and installs Argo CD. Argo CD then installs everything else from GitHub
([delivery.md](delivery.md#argo-cd)). A new cluster takes 30-40 minutes, mostly pulling images.

**The cluster runs what's on `main`, not your working tree.** To try a branch, push it and run
`REVISION=<branch> bash scripts/kind-up.sh`. Argo CD undoes `kubectl apply` and `kubectl set env` within minutes.

| URL | What |
|-----|------|
| http://storefront.localhost/products | the API (only `/products`, `/cart` and `/orders`; `/actuator` stays internal) |
| http://grafana.localhost | Grafana (admin/admin) |
| http://prometheus.localhost | Prometheus |
| http://alertmanager.localhost | Alertmanager |

`*.localhost` resolves to 127.0.0.1 without hosts-file entries. Put load on it:

```bash
kubectl --context kind-storefront -n storefront create configmap k6-script --from-file=loadtest/checkout.js
kubectl --context kind-storefront apply -f k8s/loadtest/k6-job.yaml
```

The `storefront` namespace enforces Pod Security `restricted`, and its NetworkPolicies deny everything except the paths
the app needs (`bash scripts/netpol-check.sh` checks both directions). A new pod there needs a compliant
`securityContext`, and the `app.kubernetes.io/component: loadtest` label if it should reach the app.

Three problems with kind on Windows are already handled:

- **etcd stalls on the virtual disk.** Slow `fsync` made etcd time out and controllers crash-loop. etcd runs with
  `--unsafe-no-fsync`.
- **Postgres commits stall on the same disk.** The kind overlay sets `synchronous_commit: "off"`, which brought checkout
  p95 from 2 s to about 240 ms.
- **Slow JVM startup.** The app can take 60-70 s to start on a busy cluster. A `startupProbe` gives it up to 3 minutes.

## Experiments

Predict what you'll see before running each one. The first three use Compose, with k6 running in a second terminal.

1. **Payment outage.** `PAYMENT_FAILURE_RATE=0.3 docker compose up -d storefront-api`

   The 5m burn rate jumps to about 60x, but the page waits for a longer window to agree. That took 13m 45s on a cluster
   with days of history ([postmortem](postmortems/2026-10-27-k3s-soak-fast-burn.md)). It's sooner on a new Prometheus,
   whose long windows are still nearly empty.
2. **Slow provider, two checkout designs.** `PAYMENT_LATENCY_MS=1500 docker compose up -d storefront-api`, then the same
   with `CHECKOUT_MODE=single-tx` in front. Load both with:

   ```bash
   docker compose --profile load run --rm --no-deps -e PROFILE=checkout-stress -e VUS=30 k6
   ```

   `single-tx` calls the payment provider inside the database transaction, so carts sharing a product queue behind each
   other. The default `saga` mode holds its locks for milliseconds. Without `--no-deps`, `run` recreates the API with the
   default settings. Diagrams and measurements: [checkout.md](architecture/checkout.md).
3. **Stockouts.** `RESTOCK_LEVEL=20 docker compose up -d storefront-api`

   `out_of_stock` grows between restocks. The checkout SLO doesn't move, because a stockout isn't a reliability failure
   ([slo.md](slo.md)).
4. **Kill a pod** (kind).

   ```bash
   k="kubectl --context kind-storefront -n storefront"
   $k delete "$($k get pods -l app=storefront-api -o name | head -1)" --wait=false
   ```

   Two pods keep serving while the third is replaced.
5. **Autoscaling** (kind). KEDA scales on request rate, with CPU as a backstop:

   ```bash
   kubectl set env --local -f k8s/loadtest/k6-job.yaml PROFILE=checkout-stress VUS=60 -o yaml |
     kubectl --context kind-storefront apply -f -
   kubectl --context kind-storefront -n storefront get hpa -w
   ```

   Create the `k6-script` ConfigMap first (above), and delete an earlier `k6-load` Job.

`docker compose up -d storefront-api` without variables puts the defaults back. The scripted versions, which record a
timeline, are in [scripts/experiments](../scripts/experiments/README.md).

## Tests and checks

The tests run the app against a real Postgres through Testcontainers, so Docker must be running:

```bash
cd app && mvn verify
```

The recording rules and burn-rate alerts live in `prometheus/rules/`. After editing them, run their unit tests and
regenerate the Kubernetes copies:

```bash
docker run --rm -v "$PWD/prometheus:/src" -w /src --entrypoint promtool prom/prometheus:v3.15.0 test rules tests/slo_test.yml tests/slo_alerts_test.yml tests/canary_test.yml
sh scripts/gen-k8s-rules.sh
```

On Git Bash for Windows, prefix `docker run` with `MSYS_NO_PATHCONV=1` and use `$(pwd -W)` in place of `$PWD`.

`bash scripts/ci-k8s-check.sh` renders and validates the manifests. It needs kubectl 1.34.1, kubeconform 0.8.0 and
kube-linter 0.8.3 on your PATH. CI runs all of these on every pull request, plus a two-minute SLO smoke test on a
throwaway cluster ([delivery.md](delivery.md)).
