# Zone outage (EKS)

**No alert of its own.** Start here when every NotReady node is in one zone, AWS Health reports a zone event, or
`StorefrontProbeFailing` fires and `kubectl get nodes -L topology.kubernetes.io/zone` shows one zone down. Written from
the [zone-failure experiment](../postmortems/2026-12-06-eks-zone-failure.md). The steps for a zone that is gone are
**not yet tested**: the next zone-failure run should try them.

## What happens without you

- **Within about 80 s** the node goes NotReady, and if the database primary was in the zone, CloudNativePG promotes
  the replica. Requests fail until then and recover on their own.
- **After 5 minutes** Kubernetes evicts the zone's Deployment pods, and they start in the other zones, in the room the
  placeholder pods hold ([capacity-reserve.yaml](../../k8s/cluster/eks/capacity-reserve.yaml)).
- **Nothing replaces** the zone's StatefulSet pods (Prometheus, one of the two Alertmanagers, Argo CD's application
  controller) or its database instance, until the zone returns. `bash scripts/experiments/eks-zone-failure.sh plan`
  marks them.

So for a short outage, wait: the storefront runs on two zones. Act when the zone is degraded but not down (failures go
on), or when it has been gone long enough that you need Prometheus back (about 10 minutes).

## A degraded zone: zonal shift

The nodes are Ready but slow or failing some requests. Shift away from the zone:

```bash
az_id=$(aws ec2 describe-availability-zones --zone-names us-east-1b --query 'AvailabilityZones[0].ZoneId' --output text)
cluster_arn=$(terraform -chdir=terraform/aws/eks output -raw cluster_arn)
aws arc-zonal-shift start-zonal-shift --resource-identifier "$cluster_arn" --away-from "$az_id" \
  --expires-in 2h --comment "zone degraded"
```

EKS drops the zone's endpoints from Services, cordons its nodes, and stops Karpenter and the node group launching
there. It does **not** evict pods (run 3): whatever runs only in that zone keeps running there. End it with
`aws arc-zonal-shift cancel-zonal-shift --zonal-shift-id <id>`; EKS uncordons the nodes within a minute.

## A zone that is gone: zonal shift, then the out-of-service taint

1. **Start the zonal shift** (above), so Karpenter stops launching into the zone. Without it Karpenter can't tell the
   zone is gone, and in run 2 it put the node it needed there.
2. **Make sure the zone's nodes are down.** The next step lets their volumes attach elsewhere, which Kubernetes allows
   only for a node that is shut down: a node that is merely cut off (as in the experiment) still runs, and the old
   database primary on it still has its volume. Stop them:
   ```bash
   aws ec2 stop-instances --instance-ids $(aws ec2 describe-instances \
     --filters Name=availability-zone,Values=us-east-1b Name=tag:kubernetes.io/cluster/storefront-eks,Values=owned \
               Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId' --output text)
   ```
   The node group may replace a stopped node; with the shift on, it launches the replacement in a healthy zone.
3. **Taint each of the zone's nodes out of service:**
   ```bash
   kubectl taint nodes <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
   ```
   Kubernetes deletes the node's pods at once and detaches their volumes, so the StatefulSets start theirs elsewhere.
   The zone's database instance stays Pending: its EBS volume can't leave the zone. The database runs on one instance.
4. **Check:** Prometheus and both Alertmanagers ready (`kubectl -n monitoring get pods`), the API at 3 of 3, nothing
   else Pending.

## When the zone is back

1. Start the stopped instances, if the node group hasn't replaced them.
2. Remove the taint: `kubectl taint nodes <node> node.kubernetes.io/out-of-service-`.
3. Cancel the zonal shift.
4. Check the database is back to 2 of 2: `kubectl -n storefront get cluster storefront-db`. The old instance rejoins
   as the replica on its own volume.
5. Pods don't move back on their own: the zone stays emptier until the next rollout or node replacement.

## After

Postmortem ([template](../postmortem-template.md)). Take the outage's length from the probers or the probe, not the
SLIs: requests that hang never reach the API's counters.
