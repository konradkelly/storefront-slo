"""The load generator's alert, in Grafana Cloud (docs/eks.md, "The load generator").

    python scripts/grafana_cloud_alerts.py apply    # create or update it; safe to rerun
    python scripts/grafana_cloud_alerts.py status   # its state, and what k6 sees now; changes nothing
    python scripts/grafana_cloud_alerts.py remove   # delete the rule, its folder and its contact point

k6 on EC2 sees the store from outside, and only Grafana Cloud has its metrics. The clusters' own alerts can't see a
broken load balancer or DNS name: nothing arrives, so nothing fails, and the synthetic probe starts inside the cluster.
The rule is grafana/cloud-alerts/loadgen.json: over 5% of k6's requests failed in 5 minutes, for 1 minute.

It pages straight to Slack's #alerts-page, with the same webhook as Alertmanager (alertmanager/secrets/slack-page-url),
which `apply` stores in Grafana Cloud. The stack's other alerts and its notification policies aren't touched.

Needs k8s/monitoring/secrets/grafana-cloud-alerts.env, gitignored (README.md there says how to get the token):
    GRAFANA_URL=https://<your stack>.grafana.net
    GRAFANA_SA_TOKEN=glsa_...
"""
import json
import os
import pathlib
import sys
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
ENV_FILE = ROOT / "k8s/monitoring/secrets/grafana-cloud-alerts.env"
RULES_FILE = ROOT / "grafana/cloud-alerts/loadgen.json"
SLACK_FILE = ROOT / "alertmanager/secrets/slack-page-url"
FOLDER = "storefront-loadgen"
CONTACT = "storefront-page"  # its uid and its name
PROV = "/api/v1/provisioning"


def settings():
    """The environment first (the tests use it), then the file."""
    values = {}
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text(encoding="utf-8").splitlines():
            key, sep, value = line.strip().partition("=")
            if sep and not key.startswith("#"):
                values[key] = value.strip()
    url = os.environ.get("GRAFANA_URL") or values.get("GRAFANA_URL")
    token = os.environ.get("GRAFANA_SA_TOKEN") or values.get("GRAFANA_SA_TOKEN")
    if not url or not token:
        sys.exit(f"Set GRAFANA_URL and GRAFANA_SA_TOKEN in {ENV_FILE.relative_to(ROOT).as_posix()} (README.md there)")
    # Grafana Cloud's own Prometheus data source has this uid in every stack.
    datasource = os.environ.get("GRAFANA_DATASOURCE_UID") or values.get("GRAFANA_DATASOURCE_UID") or "grafanacloud-prom"
    return url.rstrip("/"), token, datasource


URL = TOKEN = DATASOURCE = None


def api(method, path, body=None, missing_ok=False):
    request = urllib.request.Request(
        URL + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            text = response.read()
            return json.loads(text) if text else {}
    except urllib.error.HTTPError as error:
        if error.code == 404 and missing_ok:
            return None
        # Only Grafana's message: never the request, which can carry the webhook or the token.
        detail = error.read().decode(errors="replace")[:300]
        hint = " (does the service account have the Editor role?)" if error.code in (401, 403) else ""
        sys.exit(f"{method} {path}: HTTP {error.code}{hint}\n{detail}")
    except (urllib.error.URLError, TimeoutError) as error:
        sys.exit(f"Can't reach {URL}: {getattr(error, 'reason', error)}. Safe to run again.")


def query(expr):
    """One number, or None with no data. Through the same data source as the rule, so it proves that works."""
    body = {"from": "now-5m", "to": "now", "queries": [{
        "refId": "A", "datasource": {"uid": DATASOURCE}, "expr": expr, "instant": True, "range": False}]}
    result = api("POST", "/api/ds/query", body)["results"]["A"]
    if result.get("error"):
        sys.exit(f"The data source {DATASOURCE} answered: {result['error']}")
    for frame in result.get("frames", []):
        values = frame["data"]["values"]
        if len(values) > 1 and values[1]:
            return values[1][0]
    return None


def show_k6(expr):
    requests = query('sum(increase(k6_http_reqs_total{source="loadgen"}[5m]))')
    if requests is None:
        print("k6: nothing from the load generator in the last 5 minutes (bash scripts/loadgen.sh status)")
        return
    failed = query(expr)
    print(f"k6: {requests:.0f} requests in the last 5 minutes, {100 * (failed or 0):.1f}% failed")


def load_group():
    return json.loads(RULES_FILE.read_text(encoding="utf-8").replace("DATASOURCE_UID", DATASOURCE))


def folder_exists():
    # From the list: asking for a folder that doesn't exist is a 403 for an Editor, not a 404.
    return any(folder["uid"] == FOLDER for folder in api("GET", "/api/folders?limit=1000"))


def apply():
    if not SLACK_FILE.exists() or not SLACK_FILE.read_text().strip():
        sys.exit(f"{SLACK_FILE.relative_to(ROOT).as_posix()} is missing (README.md there)")
    group = load_group()
    show_k6(group["rules"][0]["data"][0]["model"]["expr"])  # first: a wrong data source stops here

    contact = {
        "uid": CONTACT, "name": CONTACT, "type": "slack",
        "settings": {
            "url": SLACK_FILE.read_text().strip(),
            "title": '[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.severity }})',
            "text": "{{ range .Alerts }}*{{ .Annotations.summary }}*\n{{ .Annotations.description }}\n"
                    "<{{ .Annotations.runbook_url }}|Runbook>\n{{ end }}",
        },
    }
    existing = api("GET", f"{PROV}/contact-points?name={CONTACT}") or []
    if any(point["uid"] == CONTACT for point in existing):
        api("PUT", f"{PROV}/contact-points/{CONTACT}", contact)
    else:
        api("POST", f"{PROV}/contact-points", contact)
    print(f"contact point {CONTACT}: Slack, #alerts-page")

    if not folder_exists():
        api("POST", "/api/folders", {"uid": FOLDER, "title": "Storefront load generator"})
    for rule in group["rules"]:
        rule.update(folderUID=FOLDER, ruleGroup=group["title"], orgID=1)
        # Straight to the contact point, past the notification policies. Re-sent hourly while it fires, as
        # alertmanager.yml does for a page.
        rule["notification_settings"] = {
            "receiver": CONTACT, "group_wait": "10s", "group_interval": "5m", "repeat_interval": "1h"}
    group["folderUid"] = FOLDER
    api("PUT", f"{PROV}/folder/{FOLDER}/rule-groups/{group['title']}", group)
    print(f"rule {group['rules'][0]['title']}: checked every {group['interval']} s")
    print(f"See it: {URL}/alerting/list")


def status():
    group = load_group()
    show_k6(group["rules"][0]["data"][0]["model"]["expr"])
    for rule in group["rules"]:
        if api("GET", f"{PROV}/alert-rules/{rule['uid']}", missing_ok=True) is None:
            print(f"{rule['title']}: not installed (python scripts/grafana_cloud_alerts.py apply)")
            continue
        state = "installed, not evaluated yet"
        groups = api("GET", "/api/prometheus/grafana/api/v1/rules")["data"]["groups"]
        for found in (r for g in groups for r in g["rules"] if r["name"] == rule["title"]):
            state = f"{found['state']}, health {found['health']}"
        print(f"{rule['title']}: {state}")


def remove():
    group = load_group()
    for rule in group["rules"]:
        api("DELETE", f"{PROV}/alert-rules/{rule['uid']}", missing_ok=True)
    if folder_exists():
        api("DELETE", f"/api/folders/{FOLDER}")
    if any(point["uid"] == CONTACT for point in api("GET", f"{PROV}/contact-points?name={CONTACT}") or []):
        api("DELETE", f"{PROV}/contact-points/{CONTACT}")
    print("Removed the rule, its folder and its contact point")


if __name__ == "__main__":
    commands = {"apply": apply, "status": status, "remove": remove}
    if len(sys.argv) != 2 or sys.argv[1] not in commands:
        sys.exit("usage: python scripts/grafana_cloud_alerts.py apply | status | remove")
    URL, TOKEN, DATASOURCE = settings()
    commands[sys.argv[1]]()
