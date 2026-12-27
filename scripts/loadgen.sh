#!/bin/bash
# The load generator for the cutover and its soak (docs/eks.md, "The load generator"): a small EC2 instance
# (terraform/aws/loadgen) that runs loadtest/checkout.js against storefront-slo.click, so the load keeps going with
# your laptop off. k6's own metrics go to Grafana Cloud, tagged source=loadgen.
#   bash scripts/loadgen.sh up             # the instance (3-4 minutes). Before make up / make eks-up: they admit its IP
#   bash scripts/loadgen.sh start 30h      # k6 for 30 hours; VUS (5), PROFILE (browse) and BASE_URL from the
#                                          # environment if set. Starting again restarts it with the new values
#   bash scripts/loadgen.sh status         # running or not, its settings, its last log lines
#   bash scripts/loadgen.sh stop
#   bash scripts/loadgen.sh down           # destroy it; the nightly destroy does too, unless make keep
#
# COSTS MONEY while it exists: a t3.small + 1 public IPv4 ≈ $0.026/hr ≈ $0.62/day.
#
# No SSH: every command runs on the instance through SSM Run Command, with your AWS login.
set -euo pipefail
cd "$(dirname "$0")/.."
export AWS_REGION=${AWS_REGION:-us-east-1}
# Git Bash would rewrite arguments that look like paths (the parameter JSON below) before aws.exe sees them.
export MSYS_NO_PATHCONV=1

# aws.exe ends its text output's lines with \r on Windows.
aws() { (set -o pipefail; command aws "$@" | tr -d '\r'); }
tf() { terraform -chdir=terraform/aws/loadgen "$@"; }
source scripts/lib/tfstate.sh # state_list
say() { echo "== $(date +%T) $*"; }
usage() {
  echo "usage: $0 up | start <duration, e.g. 30h or 90m> | status | stop | down" >&2
  exit 2
}

tf_init() {
  local account
  account=$(aws sts get-caller-identity --query Account --output text)
  tf init -input=false -reconfigure -backend-config="bucket=storefront-pulse-tfstate-$account" >/dev/null
}

instance_id() {
  local id
  id=$(aws ec2 describe-instances --filters Name=tag:Name,Values=storefront-loadgen \
    Name=instance-state-name,Values=pending,running --query 'Reservations[0].Instances[0].InstanceId' --output text)
  [[ $id == i-* ]] || { echo "No load generator is running: bash scripts/loadgen.sh up" >&2; exit 1; }
  echo "$id"
}

# remote <instance> <script>: runs the script as root on the instance, waits, and prints what it printed. The script
# travels base64-encoded, so no quoting survives into the JSON. Fails if the script did.
remote() {
  local id=$1 b64 cid status out err i
  b64=$(printf '%s\n' "$2" | base64 -w0)
  cid=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript --comment scripts/loadgen.sh \
    --parameters "{\"commands\":[\"echo $b64 | base64 -d | bash\"],\"executionTimeout\":[\"900\"]}" \
    --query Command.CommandId --output text)
  for i in $(seq 330); do # 900 s on the instance, and some to spare
    status=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$id" --query Status --output text \
      2>/dev/null || echo Pending) # InvocationDoesNotExist for the first moment
    case "$status" in Pending|InProgress|Delayed) sleep 3 ;; *) break ;; esac
  done
  out=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$id" --query StandardOutputContent --output text)
  err=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$id" --query StandardErrorContent --output text)
  [ -n "$out" ] && printf '%s\n' "$out"
  [ -n "$err" ] && printf '%s\n' "$err" >&2
  [ "$status" = Success ] || { echo "On the instance: $status" >&2; return 1; }
}

# The first boot installs k6 (terraform/aws/loadgen/templates). Wait for it, then check it worked.
WAIT_FOR_BOOT='cloud-init status --wait >/dev/null 2>&1 || true
test -x /usr/local/bin/k6 || { echo "k6 is not installed:"; tail -20 /var/log/storefront-loadgen-init.log; exit 1; }'

up() {
  local id ip i
  say "Terraform: a VPC, an instance, its Elastic IP and role (about 1 minute)"
  tf_init
  tf apply -input=false -auto-approve
  id=$(tf output -raw instance_id)
  ip=$(tf output -raw public_ip)
  say "Waiting for $id to register with SSM"
  for i in $(seq 60); do
    [ "$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$id" \
      --query 'InstanceInformationList[0].PingStatus' --output text)" = Online ] && break
    [ "$i" = 60 ] && { echo "Not registered after 10 minutes. Its console output: aws ec2 get-console-output --instance-id $id" >&2; exit 1; }
    sleep 10
  done
  say "Waiting for its first boot to install k6"
  remote "$id" "$WAIT_FOR_BOOT
/usr/local/bin/k6 version"
  say "done"
  echo "Address:   $ip"
  echo "The clusters' load balancers admit it once make up / make eks-up have run since it came up: they look it up."
  echo "Run them now if they were already up (both are safe to rerun). Then: bash scripts/loadgen.sh start 30h"
  echo "Shell:     aws ssm start-session --target $id"
}

start() {
  local duration=${1:-} vus=${VUS:-5} profile=${PROFILE:-browse} base=${BASE_URL:-http://storefront-slo.click} id
  # Checked here, because they end up in a file on the instance that systemd reads.
  [[ $duration =~ ^([0-9]+[hms])+$ ]] || usage
  [[ $vus =~ ^[1-9][0-9]{0,2}$ ]] || { echo "VUS=$vus: a number from 1 to 999" >&2; exit 2; }
  [[ $profile =~ ^(browse|checkout-stress)$ ]] || { echo "PROFILE=$profile: browse or checkout-stress" >&2; exit 2; }
  [[ $base =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || { echo "BASE_URL=$base: scheme and host only" >&2; exit 2; }
  id=$(instance_id)
  say "Starting k6 on $id: $vus VUs, $profile, for $duration, against $base"
  # DNS_TTL: k6 looks the name up again every 10 s and opens new connections each session, so DNS weights move it
  # (loadtest/checkout.js, scripts/traffic-ramp.sh).
  remote "$id" "set -euo pipefail
$WAIT_FOR_BOOT
code=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 $base/products || true)
echo \"GET $base/products from the instance: \$code\"
[ \"\$code\" = 200 ] || echo 'Not a 200. If it timed out (000), that load balancer does not admit this instance yet: rerun make up or make eks-up. k6 retries every 30 s.'
printf '%s\n' BASE_URL=$base DURATION=$duration VUS=$vus PROFILE=$profile DNS_TTL=10s > /etc/k6/run.env
systemctl enable k6-load >/dev/null 2>&1
systemctl restart k6-load
sleep 10
echo \"k6-load: \$(systemctl is-active k6-load)\""
  echo "Watch it: bash scripts/loadgen.sh status, or k6_http_reqs_total{source=\"loadgen\"} in Grafana Cloud"
}

status() {
  local id
  id=$(instance_id)
  remote "$id" 'echo "k6-load: $(systemctl is-active k6-load) since $(systemctl show -p ActiveEnterTimestamp --value k6-load)"
cat /etc/k6/run.env 2>/dev/null || echo "never started"
journalctl -u k6-load -n 15 --no-pager -o short-iso'
}

stop() {
  local id
  id=$(instance_id)
  remote "$id" 'systemctl disable --now k6-load >/dev/null 2>&1 || true
echo "k6-load: $(systemctl is-active k6-load)"'
}

# AWS APIs only, no SSM, so the nightly destroy (.github/workflows/k3s-nightly-destroy.yml) can run it too.
down() {
  local resources
  tf_init
  resources=$(state_list) # its own line: under set -e, an unreadable state stops here
  if [ -z "$resources" ]; then
    echo "Nothing in the load generator's state: nothing to destroy."
    return
  fi
  tf destroy -input=false -auto-approve
}

case "${1:-}" in
  up) up ;;
  start) start "${2:-}" ;;
  status) status ;;
  stop) stop ;;
  down) down ;;
  *) usage ;;
esac
