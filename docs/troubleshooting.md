# Troubleshooting

Known problems and how to fix them. If yours is not here, open an [issue](https://github.com/n8n-io/terraform-aws-n8n/issues).

For a `terraform destroy` that hangs, see [destroy-cleanup.md](./destroy-cleanup.md).

## `terraform apply`: `no cached repo found ... hashicorp-index.yaml`

### Symptom

One or more `helm_release` resources fail to create:

```text
Error: could not download chart: no cached repo found.
(try 'helm repo update'):
open /Users/<you>/Library/Caches/helm/repository/<repo>-index.yaml: no such file or directory
```

### Cause

The Terraform Helm provider embeds Helm 3 and reads the local Helm CLI's repository cache. If your Helm CLI is Helm 4, the cache layout differs and the provider cannot find the index files.

### Fix

Populate the cache once, then re-run `terraform apply`:

```bash
helm repo add eks            https://aws.github.io/eks-charts
helm repo add kedacore       https://kedacore.github.io/charts
helm repo add autoscaler     https://kubernetes.github.io/autoscaler
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm repo update
```

Installing Helm 3 in place of Helm 4 also works.

## `terraform apply`: interrupted controller install leaves a Helm release in `pending-install`

### Symptom

An apply was interrupted while a controller was installing, for example by Ctrl+C or a lost runner. The next apply fails on that controller with `cannot re-use a name that is still in use`.

### Cause

Helm recorded the release before the interruption and left it in `pending-install`. Terraform does not track it, and Helm refuses to reuse the name.

### Fix

Find the module's controller releases in a pending state:

```bash
kubectl get secret -A \
  -l 'owner=helm,status=pending-install,name in (cluster-autoscaler,metrics-server,aws-load-balancer-controller,keda)'
```

Only touch releases this module owns: `cluster-autoscaler`, `metrics-server` and `aws-load-balancer-controller` in `kube-system`, and `keda` in `keda`. On a shared cluster, other teams' releases can be pending for their own reasons.

Check the release history:

```bash
helm history <release> -n <namespace>
```

Uninstall only when the history shows a single revision in `pending-install` and nothing else is running against the cluster:

```bash
helm uninstall <release> -n <namespace> --wait --timeout 5m
terraform plan    # expect only the missing releases and what depends on them
terraform apply
```

If the uninstall fails or leaves resources in `Terminating`, resolve that before you apply again.

Do not uninstall a release in `pending-upgrade` or `pending-rollback`. Confirm that no `terraform apply` or Helm command is still running, then delete only its newest release secret, as in steps 1 and 2 of [Recovery from a stuck `pending-rollback` release](#recovery-from-a-stuck-pending-rollback-release).

## `terraform apply`: `Provider produced inconsistent result` after fixing a failed n8n upgrade

### Symptom

An n8n upgrade failed and left the release `failed`. You fixed the cause and applied again. The apply ends with errors on `.metadata.revision`, `.metadata.last_deployed` and `.values`:

```text
Error: Provider produced inconsistent result after apply

When applying changes to module.n8n.helm_release.n8n, provider
"provider[\"registry.terraform.io/hashicorp/helm\"]" produced an unexpected
new value: .metadata.revision: was cty.NumberIntVal(3), but now
cty.NumberIntVal(4).
```

### Cause

A Helm provider bug. The upgrade went through, and Terraform saved the real values.

### Fix

Confirm the release is deployed and nothing is left to do:

```bash
helm history n8n -n <namespace>   # newest revision: deployed
terraform plan                    # No changes
```

No further action is needed.

## `terraform apply`: failed first install of n8n, then `cannot re-use a name that is still in use`

### Symptom

On a new deployment, the first apply fails while installing n8n:

```text
Warning: Helm release created with warnings
Helm release "n8n" was created but has a failed status. ...
Error: Helm release error
context deadline exceeded
```

The next apply fails with `cannot re-use a name that is still in use`.

### Cause

`n8n_helm_atomic` defaults to `false`, so Helm keeps the failed release. The Helm provider does not save a failed first install to state ([hashicorp/terraform-provider-helm#1886](https://github.com/hashicorp/terraform-provider-helm/issues/1886)), so Terraform tries to create it again. Upgrades are not affected.

Common causes of a failed first install are slow node scale-up, and a worker or webhook processor that exits once with `Could not activate license` before the main pod activates it.

### Fix

Confirm the release has a single, failed revision:

```bash
helm history n8n -n <namespace>
```

Fix the cause, uninstall the release, and apply again:

```bash
helm uninstall n8n -n <namespace> --wait --timeout 5m
terraform apply
```

To avoid this, set `n8n_helm_atomic = true` for the first apply. Set it back to `false` before an upgrade that crosses a one-way database migration. See [Rolling back](./upgrading-n8n.md#rolling-back).

## Smoke test reports `HTTP 000` after a recent destroy + re-apply

### Symptom

`tests/scripts/smoke-test.sh` fails its HTTP checks with `HTTP 000`. `dig` resolves the domain, but `curl` exits with code 6 (could not resolve host).

### Cause

On macOS, `mDNSResponder` cached the NXDOMAIN answer from when the previous deployment was destroyed. It happens when you reuse a domain across destroy and apply on the same machine.

### Fix

Flush the DNS cache, or wait 5 to 15 minutes:

```bash
sudo killall -HUP mDNSResponder
```

## Webhooks return HTTP 200 with an HTML body and never execute

### Symptom

A production webhook, Form Trigger, Wait node resume or MCP Server Trigger URL returns `200` with HTML and does not run the workflow. Nothing appears in the executions list. It is most common on `/webhook-waiting`, `/form`, `/form-waiting` and `/mcp`.

For a `POST`, the same problem returns `404`. Slack and Telegram approval buttons do nothing, and the waiting execution never resumes.

### Cause

The request reached the main pods, which do not serve production webhooks. A `GET` falls through to the editor and returns its HTML. This happens with your own Ingress (`create_ingress = false`) when a catch-all rule precedes or replaces the webhook paths. An internal ALB with only a `/` rule is the usual case.

### Fix

On every Ingress in front of n8n, internal ones included, route each path in `n8n_webhook_path_prefixes` to `n8n_webhook_service_name` before any catch-all:

```hcl
dynamic "path" {
  for_each = module.n8n.n8n_webhook_path_prefixes
  content {
    path      = path.value
    path_type = "Prefix"
    backend {
      service {
        name = module.n8n.n8n_webhook_service_name
        port { number = module.n8n.n8n_service_port }
      }
    }
  }
}
```

A correctly routed webhook path that matches no workflow answers with `application/json`, for example `404 {"code":404,"message":"The requested webhook ... is not registered."}`. If it returns the editor's HTML, the path is reaching the main pods. A form path (`/form`, `/form-waiting`) returns HTML when it works, so check that the page is the form and not the editor.

See [Ingress](./ingress.md) and [`examples/split-ingress`](../examples/split-ingress/).

## An inbound CIDR restriction applies cleanly but the ALB still answers everyone

### Symptom

You set `alb_inbound_cidrs` or `alb_inbound_prefix_list_ids`, or `admin_allowed_cidr_blocks` in `examples/split-ingress` (which restricts only the internal admin ALB; restrict the public webhook ALB with the `alb.ingress.kubernetes.io/inbound-cidrs` annotation on its Ingress in `ingress.tf`). The apply succeeds and the annotation is on the Ingress, but the ALB's security group still allows `0.0.0.0/0` or another range.

### Cause

Check these in order:

1. `ingress_annotations` sets `alb.ingress.kubernetes.io/security-groups`. The controller then stops managing the ALB's security group and ignores source restrictions. The plan warns about this.
2. `ingress_annotations` sets the same annotation key as the input. It wins over the input. The plan warns about this.
3. On your own Ingress only: an `IngressClassParams` bound to the IngressClass sets `spec.inboundCIDRs` or `spec.prefixListsIDs`. The controller uses those and ignores the Ingress annotation. This applies when the Ingress sets `spec.ingressClassName` and not the `kubernetes.io/ingress.class` annotation, as both Ingresses in `examples/split-ingress` do. The module-managed Ingress is not affected.

   ```bash
   # Empty output rules this cause out.
   kubectl get ingressclass alb -o jsonpath='{.spec.parameters.name}{"\n"}'
   kubectl get ingressclassparams <name> \
     -o jsonpath='{.spec.inboundCIDRs}{"\n"}{.spec.prefixListsIDs}{"\n"}'
   ```

   Clear those fields, or manage the allow-list there and leave the Terraform inputs empty.

### Fix

Change the Terraform inputs and apply. Do not edit the security group by hand: the controller reverts it.

Verify against the security group, not the annotation:

```bash
ALB_ARN=$(aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?DNSName=='$(kubectl get ingress n8n-ingress -n n8n \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')'].LoadBalancerArn" --output text)
aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[].SecurityGroups' --output text
aws ec2 describe-security-groups --group-ids <sg-id> \
  --query 'SecurityGroups[].IpPermissions[].{From:FromPort,CIDRs:IpRanges[].CidrIp,Prefixes:PrefixListIds[].PrefixListId}'
```

The Ingress is `n8n-ingress` when the module manages it, and `n8n-admin-internal` or `n8n-webhook-public` in `examples/split-ingress`.

## A prefix-list restriction takes the ALB offline for every source

### Symptom

After you set `alb_inbound_prefix_list_ids`, the apply succeeds and then every request times out. The ALB's security group has no ingress rules:

```bash
aws ec2 describe-security-groups --group-ids <sg-id> \
  --query 'SecurityGroups[].IpPermissions'   # returns []
kubectl describe ingress n8n-ingress -n n8n | tail -5
# Warning  FailedDeployModel ... api error RulesPerSecurityGroupLimitExceeded
```

### Cause

A prefix list counts against the rules-per-security-group quota (default 60, quota code `L-0EA8095F`) by its maximum number of entries, not as one rule. The controller writes each source once per listener port, and the ALB listens on 80 and 443. The CloudFront origin-facing list has a weight of 55, so with one CIDR it needs 2 x (55 + 1) = 112 rules.

The controller removes the existing rules, fails to add the new ones, and retries forever.

### Fix

Do one of these, then apply:

- Keep 2 x (combined prefix-list weight + number of `alb_inbound_cidrs` entries) within the quota.
- Move the ranges into `alb_inbound_cidrs`.
- Request a quota increase before you reference large lists.

The controller restores the rules on its next reconcile. Adding rules by hand does not help: the controller reverts them.

## Caller-owned Ingress fails with `namespaces "n8n" not found`

### Symptom

On the first apply with `create_ingress = false`, your own Ingress or other namespaced resource fails. A second apply succeeds.

```text
Error: Failed to create Ingress 'n8n/my-ingress' because: namespaces "n8n" not found
```

### Cause

Your resource does not depend on the module, so Terraform created it before the namespace.

### Fix

Depend on the whole module. This also makes the Ingress wait for the n8n Services:

```hcl
resource "kubernetes_ingress_v1" "mine" {
  # ...
  depends_on = [module.n8n]
}
```

With `create_namespace = false`, create the namespace before you apply the module.

## Multi-main crash-loops after a rolling restart, Helm stuck in `pending-rollback`

### Symptom

After an upgrade, node rotation or other rolling restart, new main pods crash-loop on a license error:

- `feat:multipleMainInstances` is reported as unavailable although the license includes it.
- `n8n license:info` shows no entitlements although the key is correct.

With `n8n_helm_atomic = true`, the rollback also times out and leaves the release in `pending-rollback`. Every later apply then fails. With `n8n_helm_atomic = false` (the default), the apply fails and leaves the release `failed`.

### Cause

`n8n_license_detach_floating_on_shutdown` is `true`. The leader main then releases the shared license when it shuts down, and a main that starts before a new leader is elected finds no license.

### Fix

Leave `n8n_license_detach_floating_on_shutdown` at its default, `false`, whenever you run more than one main. Then apply again. If the release is in `pending-rollback`, recover it first.

### Recovery from a stuck `pending-rollback` release

1. List the release's Helm secrets, oldest first:

   ```bash
   kubectl -n <namespace> get secrets -l owner=helm,name=<release> \
     --sort-by=.metadata.creationTimestamp
   ```

2. Delete the newest one, which is the pending revision. Keep the older revisions:

   ```bash
   kubectl -n <namespace> delete secret sh.helm.release.v1.<release>.v<N>
   ```

3. Run `terraform apply` with `n8n_license_detach_floating_on_shutdown = false`.

4. Confirm the license on a main pod:

   ```bash
   kubectl exec -n <namespace> <main-pod> -c n8n-main -- n8n license:info
   ```

## Single-main Deployment stuck with extra main pods after a failed switch to `n8n_main_hpa_min_replicas >= 2`

### Symptom

You raised `n8n_main_hpa_min_replicas` from 1 with `n8n_helm_atomic = true`. The new mains crash-looped, typically on `Your license does not allow for feat:multipleMainInstances`, and Helm rolled back. Helm reports `deployed` and `terraform plan` shows no changes, but:

- `kubectl get deployment n8n-main` shows `replicas: 1`.
- `kubectl get rs` shows two active ReplicaSets: one with two old mains, one with the crash-looping pod.
- Both old mains act as leader (`Detected 2 instances claiming leader role`), so scheduled workflows can run twice.

It does not recover by itself.

### Cause

A Kubernetes limitation: a `Recreate` Deployment with two active ReplicaSets is not reconciled after this rollback ([kubernetes/kubernetes#135483](https://github.com/kubernetes/kubernetes/issues/135483)).

### Fix

Scale the ReplicaSet with the crash-looping pods (the highest revision) to zero:

```bash
kubectl -n <namespace> get rs -l app.kubernetes.io/component=main \
  -o custom-columns=NAME:.metadata.name,DESIRED:.spec.replicas,REV:.metadata.annotations.deployment\\.kubernetes\\.io/revision
kubectl -n <namespace> scale rs <replicaset> --replicas=0
```

The other ReplicaSet drops to one pod within seconds. Before you apply again, fix the cause: keep `n8n_main_hpa_min_replicas = 1` on a Business license, or activate a license with `feat:multipleMainInstances`. See [Single-main maintenance](./upgrading-n8n.md#single-main-maintenance).

## Pods stay `Pending` with `Insufficient cpu` and the node group never grows

### Symptom

Some n8n pods never schedule, often during a rolling update. `kubectl describe pod` reports:

```text
0/6 nodes are available: 6 Insufficient cpu
```

The Cluster Autoscaler logs that the node group is at its maximum size.

### Cause

The autoscaler maximums ask for more CPU than `node_max` nodes can provide. `terraform plan` warns about this with `Warning: Check block assertion failed` and both numbers.

```bash
# What the autoscalers aim for
kubectl -n <namespace> get hpa
kubectl -n <namespace> get scaledobject

# What the nodes can give
kubectl get nodes -o custom-columns='NODE:.metadata.name,ALLOCATABLE_CPU:.status.allocatable.cpu'
```

### Fix

Make the total CPU requests at maximum replicas fit the node group at `node_max`. Change one or more of:

- the maximums: `n8n_main_hpa_max_replicas`, `n8n_webhook_hpa_max_replicas`, `n8n_worker_keda_max_replicas`
- the per-pod CPU requests
- `node_instance_type` or `node_max`

While `n8n_worker_keda_pause = true`, a `n8n_worker_keda_paused_replica_count` above `n8n_worker_keda_max_replicas` counts as the worker maximum.

## Webhook processor HPA thrashes, or pods OOMKill, with `n8n_reinstall_missing_packages = true`

### Symptom

With `n8n_reinstall_missing_packages = true`, during a rolling restart:

- The webhook processor HPA scales up on every rollout until capacity runs out.
- Webhook processor pods are OOMKilled (exit 137) and restart in a loop. Package directories can be left corrupted (`ENOTEMPTY`, `tar: invalid magic`).

`terraform plan` warns about this combination.

### Cause

Every pod runs npm installs at startup. The installs need more CPU and memory than the webhook processor defaults allow (`300m` to `800m` CPU, `1Gi` memory limit).

### Fix

Raise the webhook processor resources:

```hcl
n8n_webhook_cpu_request    = "800m"
n8n_webhook_cpu_limit      = "1500m"
n8n_webhook_memory_request = "1Gi"
n8n_webhook_memory_limit   = "2Gi"
```

To stop a short startup spike from triggering a scale-up, also set:

```hcl
n8n_webhook_hpa_scale_up_stabilization_window_seconds = 300
```

The rolling restart that follows repairs corrupted package directories.

## `terraform plan` fails with `Get "http://localhost/...": connect: connection refused` on `create_eks = false`

### Symptom

A deployment with `create_eks = false` has applied once. A later plan fails while refreshing Kubernetes resources:

```text
Error: Get "http://localhost/api/v1/namespaces/n8n": dial tcp [::1]:80: connect: connection refused

  with module.n8n.kubernetes_namespace.n8n[0],
```

### Cause

The same configuration manages the existing cluster, and a change is pending on something that cluster depends on, such as a subnet tag. Terraform then cannot read the cluster endpoint during the plan, and the Kubernetes provider falls back to `localhost`.

### Fix

Apply the pending change by itself, then plan again:

```bash
terraform apply -target=module.vpc   # or whatever carries the pending change
terraform plan
```

Do not use `-refresh=false`. That plan does not reflect the real cluster or account and is not safe to apply.

## LBC fails with `couldn't auto-discover subnets: ... are tagged for other clusters`, deploying a second stack into a VPC another n8n deployment already uses

### Symptom

The AWS Load Balancer Controller cannot create the ALB:

```text
couldn't auto-discover subnets: unable to resolve at least one subnet.
Evaluated 2 subnets: 2 are tagged for other clusters, and 0 have
insufficient available IP addresses
```

### Cause

The subnets carry `kubernetes.io/cluster/<other-cluster-name>=shared` from another cluster. The controller treats them as belonging to that cluster and skips them.

### Fix

Name the subnets explicitly:

```hcl
ingress_annotations = {
  "alb.ingress.kubernetes.io/subnets" = "subnet-0123456789abcdef0,subnet-0fedcba9876543210"
}
```

## Two n8n deployments sharing one external Redis interfere with each other's workflow activation

### Symptom

Activating a workflow fails with `webhook not registered`, however often you retry. Another n8n deployment uses the same Redis.

### Cause

Both deployments use the same Redis key prefix, `n8n`, so each receives the other's commands. This affects any two n8n installs on one Redis.

### Fix

Set a different `redis_key_prefix` on every deployment that shares the Redis:

```hcl
redis_key_prefix = "tenant-a"
```

Leave it unset when the module creates the Redis (`create_elasticache = true`, the default). See [Redis](./redis.md).
