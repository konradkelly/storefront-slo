# Monitoring secrets (gitignored)

Only this README is committed.

## grafana-cloud.env

Lets the k3s and EKS clusters' Prometheus copy their key metrics to Grafana Cloud
(`k8s/platform/files/kps-remote-write.yaml`), so they survive `make down`. The clusters don't read this file: run
`bash scripts/secrets-push.sh` after writing or changing it, and it goes to Parameter Store (docs/eks.md,
"Secrets"), where `make up` and EKS's External Secrets read it.

1. Create a free Grafana Cloud account and stack.
2. **Connections → Add new connection → Hosted Prometheus metrics**, or the stack's **Prometheus → Details** page.
   It shows the remote-write URL and the username (a number).
3. Create an **access policy token** with the `metrics:write` scope only. Prometheus never needs to read.
4. Write the file:

   ```
   GRAFANA_CLOUD_PROM_URL=https://prometheus-prod-XX-prod-us-east-0.grafana.net/api/prom/push
   GRAFANA_CLOUD_PROM_USER=1234567
   GRAFANA_CLOUD_TOKEN=glc_...
   ```

5. Run `bash scripts/secrets-push.sh`, then `make up` (or rerun it on a running cluster).

To view the data, import `grafana/dashboards/storefront.json` and `slo.json` into the Grafana Cloud stack
(Dashboards → New → Import) and pick its Prometheus data source; both dashboards use a `datasource` variable.
Every series carries `cluster="k3s-aws"`.

## grafana-cloud-alerts.env

Lets `python scripts/grafana_cloud_alerts.py apply` install the load generator's alert in Grafana Cloud
(docs/eks.md, "The load generator"). Only that script reads it, on your machine; it doesn't go to Parameter Store.
The token above can't do this: it only writes metrics.

1. Open your stack's Grafana, `https://<your stack>.grafana.net`.
2. **Administration → Users and access → Service accounts → Add service account**: any name, role **Admin**. An
   Editor can save the contact point but not the rule: Grafana's provisioning API wants `alert.provisioning:write`,
   which only Admins have. Delete the service account once `apply` has run.
3. **Add service account token**, with an expiry of a day or so: it's only needed while you run the script, and the
   alert keeps working after it expires.
4. Write the file:

   ```
   GRAFANA_URL=https://<your stack>.grafana.net
   GRAFANA_SA_TOKEN=glsa_...
   ```

The script also stores the #alerts-page webhook (`alertmanager/secrets/slack-page-url`) in Grafana Cloud, as a
contact point.
