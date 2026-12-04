# Troubleshooting

Issues observed in real deployments and how to resolve them. If you hit something not covered here, open an issue.

## `terraform apply`: `no cached repo found ... hashicorp-index.yaml`

### Symptom

One or more `helm_release` resources fail at create time with:

```text
Error: could not download chart: no cached repo found.
(try 'helm repo update'):
open /Users/<you>/Library/Caches/helm/repository/<repo>-index.yaml: no such file or directory
```

### Cause

The `hashicorp/helm` Terraform provider embeds the Helm SDK v3 and reuses the local Helm CLI's repository cache (`$HELM_REPOSITORY_CACHE`). This is still true on the `~> 3.0` provider line this module pins: provider 3.x is a Plugin Framework rewrite, but it continues to vendor `helm.sh/helm/v3` (v3.18.5 as of provider v3.2.0), so the embedded SDK is unchanged from the 2.x era. When the system Helm CLI is **Helm 4** (released 2025), the cache layout differs slightly from the v3 SDK's expectations and the SDK fails to find the index files even though the chart URL is hard-coded in the `helm_release` block.

This is environmental, not a module bug — but anyone running Helm 4 on macOS will see it. The workaround below is unchanged under provider 3.x. (Note: if the repository cache is already populated — for example from earlier `helm repo add`/`helm repo update` runs — the apply succeeds without intervention; the failure only appears against an empty or Helm-4-only cache.)

### Fix

Pre-populate the v3-compatible cache once before the first apply:

```bash
helm repo add eks            https://aws.github.io/eks-charts
helm repo add kedacore       https://kedacore.github.io/charts
helm repo add autoscaler     https://kubernetes.github.io/autoscaler
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm repo update
```

Then re-run `terraform apply`. Already-created resources are skipped; only the failed `helm_release`s are retried.

If your environment supports it, downgrading to Helm 3 also resolves the issue:

```bash
brew uninstall helm
brew install helm@3
```

## `terraform apply`: KEDA install fails on AWS LBC webhook

### Symptom

```text
Error: release keda failed, and has been uninstalled due to atomic being set:
Internal error occurred: failed calling webhook "mservice.elbv2.k8s.aws":
no endpoints available for service "aws-load-balancer-webhook-service"
```

### Cause

The AWS Load Balancer Controller registers a cluster-wide `MutatingWebhookConfiguration` (`mservice.elbv2.k8s.aws`) that intercepts **every** Service creation, not just ALB-targeted ones. If KEDA installs in parallel with LBC, the webhook may already be registered before LBC pods are Ready, so KEDA's metrics/admission Services are rejected.

### Fix

The module installs the controllers one at a time, and KEDA installs last, after `helm_release.lbc`. LBC has `wait = true`, so its install has finished and its pods were Ready before KEDA's Services reach the webhook. If you hit this on an older revision of the module, re-run `terraform apply`. By the time the second apply starts, LBC is up and KEDA installs cleanly.

## `terraform apply`: interrupted controller install leaves a Helm release in `pending-install`

### Symptom

On a fresh apply, one controller release fails, often on a transient API timeout from the new EKS control plane:

```text
Error: installation failed
  with module.n8n.module.controllers.helm_release.metrics_server[0],
unable to build kubernetes objects from release manifest: error validating
"": error validating data: failed to download openapi: unexpected error when
reading response body. Please retry. Original error: context deadline
exceeded
```

On module versions that installed the controllers in parallel, Terraform could then report `Error: Request cancelled` for the other controller releases that were still installing. That error indicates a provider operation was cancelled; it does not establish why, and the cause in the observed case was not confirmed. One of them can be left behind as a Helm release in `pending-install` with no Kubernetes objects behind it. Terraform does not track that release, so the next `terraform apply` is expected to fail on it with `cannot re-use a name that is still in use`. That retry error follows from Helm's source; it has not been observed directly.

### Cause

The install was interrupted before Helm's own failure handling ran. A failure inside Helm either happens before the release is recorded, leaving nothing behind, or is rolled back by `atomic = true`. Neither applies to an install that was interrupted after the release was recorded. `cleanup_on_fail` applies to upgrades only. Helm's install then refuses to reuse the name: `replace` only allows it for a release in `uninstalled` or `failed` state, and an upgrade refuses any release in a pending state. So neither `replace` nor `upgrade_install` gets past it (Helm v3.20.2, `pkg/action/install.go` and `pkg/action/upgrade.go`, the SDK that `hashicorp/helm` 3.3.0 vendors).

The module now installs the controllers one at a time (the Cluster Autoscaler, then metrics-server, then the AWS Load Balancer Controller, then KEDA). When one release fails, Terraform skips every later one, so none of them is in flight when the run stops, and a re-run retries them. A release can still be stranded if the apply itself is interrupted while a release is mid-install, for example by pressing Ctrl+C twice or losing the runner.

### Fix

Find the module's controller releases in a pending state:

```bash
kubectl get secret -A \
  -l 'owner=helm,status=pending-install,name in (cluster-autoscaler,metrics-server,aws-load-balancer-controller,keda)'
```

Only touch releases this module owns: `cluster-autoscaler`, `metrics-server` and `aws-load-balancer-controller` in `kube-system`, and `keda` in `keda`. On a shared cluster (`create_eks = false`, or a direct call to `modules/controllers`), other teams' Helm releases can be pending for their own reasons. The `name` label on each secret is the release name. Before removing anything, confirm it is an interrupted first install and not an operation still in progress:

```bash
helm history <release> -n <namespace>
```

Uninstall only when the history shows a single revision in `pending-install` and no apply or `helm` command is running against the cluster. For a release stuck in `pending-upgrade` or `pending-rollback`, do not uninstall it. Delete only the newest pending release secret, as in steps 1 and 2 of [Recovery from a stuck `pending-rollback` release](#recovery-from-a-stuck-pending-rollback-release); step 3 there is specific to the n8n release.

```bash
helm uninstall <release> -n <namespace> --wait --timeout 5m
terraform plan    # expect only the missing releases and what depends on them
terraform apply
```

If the uninstall fails or leaves resources in `Terminating`, stop and resolve that before applying again.

## `terraform apply`: `Provider produced inconsistent result` after fixing a failed n8n upgrade

### Symptom

An n8n upgrade failed, and the release was left `failed` (the default with
`n8n_helm_atomic = false`). You fixed the cause and applied again. The apply
ends with errors like the one below, on `.metadata.revision`,
`.metadata.last_deployed` and `.values`:

```text
Error: Provider produced inconsistent result after apply

When applying changes to module.n8n.helm_release.n8n, provider
"provider[\"registry.terraform.io/hashicorp/helm\"]" produced an unexpected
new value: .metadata.revision: was cty.NumberIntVal(3), but now
cty.NumberIntVal(4).
```

### Cause

`hashicorp/helm` 3.3.0 plans the release's `metadata` (revision, last
deployed time, values) as unchanged when the release in state is `failed`,
then returns the new values after the upgrade. Terraform reports the
mismatch as a provider bug, but the upgrade has gone through and Terraform
saves the real values.

In live tests it happened when the fix put the configuration back to what
the last good release had, for example restoring the previous image tag. A
fix that also changed another value applied cleanly.

### Fix

Confirm the release is `deployed` and that Terraform sees nothing left to do:

```bash
helm history n8n -n <namespace>   # newest revision: deployed
terraform plan                    # No changes
```

No further action is needed.

## `terraform apply`: failed first install of n8n, then `cannot re-use a name that is still in use`

### Symptom

On a new deployment, the first `terraform apply` fails while installing the
n8n release, typically on its readiness wait:

```text
Warning: Helm release created with warnings
Helm release "n8n" was created but has a failed status. ...
Error: Helm release error
context deadline exceeded
```

The next `terraform apply` plans to create `helm_release.n8n` again and fails
with `cannot re-use a name that is still in use`.

### Cause

`n8n_helm_atomic` defaults to `false`, so Helm keeps the failed release
instead of uninstalling it. On `hashicorp/helm` 3.3.0, the version this
module's lock files pin, a failed install is then not saved to Terraform
state at all
([hashicorp/terraform-provider-helm#1886](https://github.com/hashicorp/terraform-provider-helm/issues/1886)),
so Terraform does not know the release exists. Provider 2.x saved it as
tainted and replaced it on the next apply. Upgrades are not affected: the
release is already in state.

Common first-install failures are slow node scale-up and the startup
license race, where a worker or webhook processor exits once with
`Could not activate license` before the main pod activates it.

### Fix

Confirm the release is the failed first install, with a single revision:

```bash
helm history n8n -n <namespace>
```

Then fix the cause, uninstall it, and apply again. A first install has no
older n8n or data to protect:

```bash
helm uninstall n8n -n <namespace> --wait --timeout 5m
terraform apply
```

To avoid this on a new deployment, set `n8n_helm_atomic = true` for the
first apply: Helm then uninstalls a failed install itself and the next apply
starts clean. Set it back to `false` before an upgrade that crosses a
one-way database migration (see
[docs/upgrading-n8n.md](./upgrading-n8n.md#rolling-back)).

## Smoke test reports `HTTP 000` after a recent destroy + re-apply

### Symptom

`tests/scripts/smoke-test.sh` fails the HTTP health, redirect, and API checks with `HTTP 000` against the n8n URL. Direct `dig n8n.example.com` resolves correctly, but `curl https://n8n.example.com/healthz` exits with code 6 (`CURLE_COULDNT_RESOLVE_HOST`).

### Cause (macOS)

`mDNSResponder` cached the NXDOMAIN response from the previous deployment's destroy phase and is serving it for 5–15 minutes even after Terraform re-created the Route 53 alias record. `dig` and `host` bypass `mDNSResponder`; `curl`, browsers, and anything else using `getaddrinfo()` do not.

This only reproduces when the same FQDN is reused across consecutive `apply` → `destroy` → `apply` cycles on the same workstation, which is common during iterative development of this module but unusual in production.

### Fix

Flush the macOS DNS cache:

```bash
sudo killall -HUP mDNSResponder
```

Or wait for the negative cache to age out (typically 5–15 minutes). To avoid the issue entirely, use a fresh subdomain per deployment.

## Webhooks return HTTP 200 with an HTML body and never execute

### Symptom

A production webhook, Form Trigger, Wait-node resumption, or MCP Server Trigger URL returns `200` and a chunk of HTML instead of running the workflow. Nothing appears in the executions list. The caller logs a success, so the failure is silent on both ends.

Most often seen on `/webhook-waiting`, `/form`, `/form-waiting`, and `/mcp`, while plain `/webhook` works.

The same misrouting looks different for a `POST`, such as a webhook that receives one: it returns `404`, not `200`. The Slack and Telegram human-in-the-loop callbacks are the common case. The approval button in Slack shows a warning, the Telegram button does nothing, and the waiting execution never resumes.

### Cause

The request reached the **main** pods rather than the webhook processors. This module runs the chart with `disableProductionWebhooksOnMainProcess = true`, which disables five endpoint families on the mains: `/webhook`, `/webhook-waiting`, `/form`, `/form-waiting`, and `/mcp`. It also disables the two fixed paths for the Slack and Telegram human-in-the-loop callbacks, `/webhook-waiting-slack` and `/webhook-waiting-telegram`. When one of those paths hits a main pod, no handler is registered. A `GET` request then falls through to the editor's single-page-app handler, which answers `200` with the editor HTML. That handler does not serve a `POST`, so the callbacks that Slack and Telegram send get `404`.

Three ways to end up here:

- **Module version `0.2.0` or earlier**, where the built-in Ingress routed only `/webhook` and the other four fell through to the catch-all. Upgrade; all five are routed now.
- **Module version `0.6.0` or earlier, for the Slack and Telegram callbacks only.** The built-in Ingress did not route `/webhook-waiting-slack` or `/webhook-waiting-telegram`: they are separate paths that the `/webhook-waiting` prefix does not match. The callbacks are `POST` requests, so the symptom is the `404` described above. Upgrade; both paths are routed now.
- **A bring-your-own Ingress** (`create_ingress = false`) whose catch-all rule precedes or replaces the webhook prefixes. This bites the internal ALB of a two-ALB split especially easily, because it is natural to give it only a `/` rule.

### Fix

Route every prefix in `n8n_webhook_path_prefixes` to `n8n_webhook_service_name`, declared **before** any catch-all, on *every* Ingress that fronts n8n, internal ones included. Iterate the output rather than hardcoding:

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

To confirm which pods are actually behind a listener, compare the target group members with the pod IPs:

```bash
aws elbv2 describe-target-health --target-group-arn <arn> \
  --query 'TargetHealthDescriptions[].Target.Id' --output text
kubectl get pods -n n8n -o custom-columns='NAME:.metadata.name,IP:.status.podIP' --no-headers
```

A correctly routed webhook prefix returns `application/json` from n8n (for example `404 {"code":404,"message":"The requested webhook ... is not registered."}`), never `text/html`. The content type is the quickest discriminator.

See [examples/split-ingress](../examples/split-ingress/) for a worked two-ALB configuration.

## An inbound CIDR restriction applies cleanly but the ALB still answers everyone

### Symptom

A source restriction is configured, `terraform apply` succeeds with no warning, and the annotation is present on the Ingress. This covers both places the module offers one:

- the module inputs `alb_inbound_cidrs` / `alb_inbound_prefix_list_ids`, on the module-managed Ingress
- `admin_allowed_cidr_blocks` in `examples/split-ingress`, on that example's caller-owned internal ALB

```bash
# Ingress name is n8n-ingress for the module-managed one,
# n8n-admin-internal or n8n-webhook-public in examples/split-ingress.
kubectl get ingress <name> -n n8n \
  -o jsonpath='{.metadata.annotations.alb\.ingress\.kubernetes\.io/inbound-cidrs}'
```

The ALB's security group nevertheless allows `0.0.0.0/0`, or allows a range nobody configured here.

### Cause

Three possibilities, in the order worth checking. The first two are specific to the module-managed Ingress and are warned about at plan time. The third cannot affect the module-managed Ingress at all, but can affect an Ingress you wrote yourself.

1. **`ingress_annotations` sets `alb.ingress.kubernetes.io/security-groups`.** The controller stops managing the ALB's security group when you supply your own, and ignores both source restrictions: the group keeps whatever rules you gave it. Verified against LBC v3.5.0. The module raises a plan-time warning for this combination; check the plan output for it.

2. **`ingress_annotations` sets the same annotation key.** It is merged last and wins over the dedicated input. Also warned about at plan time.

3. **An `IngressClassParams` is overriding it, on a caller-owned Ingress.** If an `IngressClassParams` is bound to the IngressClass and sets `spec.inboundCIDRs` (or `spec.prefixListsIDs`), the controller uses that and ignores the Ingress annotation. It replaces rather than merges, per field.

    Two preconditions have to hold, and by default neither does:

    - The IngressClass must actually reference the params object through `spec.parameters`. The Helm chart this module installs (`aws-load-balancer-controller`, pinned by `lbc_chart_version`, default 3.6.0) creates both an `alb` IngressClass and an `alb` `IngressClassParams`, but does not wire them together, and the params object it creates has an empty spec. Filling in the spec alone changes nothing until someone also adds the reference. Everything below was verified live against chart 3.5.0. The 3.6.0 chart templates are identical to 3.5.0's, but this behavior was not re-measured on 3.6.0, and a different `lbc_chart_version` may behave differently.
    - The Ingress must be classified through `spec.ingressClassName`. The controller checks the legacy `kubernetes.io/ingress.class` annotation first and returns as soon as it matches, so an Ingress carrying that annotation never has its IngressClass or params loaded.

    **The module-managed Ingress sets `kubernetes.io/ingress.class` (see `locals.tf`), so this cause cannot apply to it.** An `IngressClassParams` can be bound and populated and the module's `alb_inbound_cidrs` still wins. That immunity is incidental rather than designed, and it would disappear if the module ever dropped the legacy annotation, which is why the mechanism is documented here rather than left out.

    Caller-owned Ingresses that set only `spec.ingressClassName`, including both Ingresses in `examples/split-ingress`, do not have that immunity and are the real audience for this cause. All of the above was verified live against LBC v3.5.0, including that the override is a replacement.

    ```bash
    # Is the params object even bound? Empty output means this cause is ruled out.
    kubectl get ingressclass alb \
      -o jsonpath='{.spec.parameters.name}{"\n"}'
    kubectl get ingressclassparams <name> \
      -o jsonpath='{.spec.inboundCIDRs}{"\n"}{.spec.prefixListsIDs}{"\n"}'
    # Is this Ingress classified by the legacy annotation? A value here also rules it out.
    kubectl get ingress <name> -n n8n \
      -o jsonpath='{.metadata.annotations.kubernetes\.io/ingress\.class}{"\n"}'
    ```

    Clear those fields to hand control back to the Ingress annotations, or manage the allow-list there instead and leave the Terraform inputs empty. Splitting it across both is the one arrangement guaranteed to confuse the next person.

### Fix

Verify against the security group the controller actually owns, rather than against the annotation:

```bash
ALB_ARN=$(aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?DNSName=='$(kubectl get ingress n8n-ingress -n n8n \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')'].LoadBalancerArn" --output text)
aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[].SecurityGroups' --output text
aws ec2 describe-security-groups --group-ids <sg-id> \
  --query 'SecurityGroups[].IpPermissions[].{From:FromPort,CIDRs:IpRanges[].CidrIp,Prefixes:PrefixListIds[].PrefixListId}'
```

Note that hand-editing that security group is not a durable fix: the controller reverts it on the next reconcile. Change the Terraform inputs and apply.

## A prefix-list restriction takes the ALB offline for every source

### Symptom

`terraform apply` succeeds after setting `alb_inbound_prefix_list_ids`, and then every source times out: the editor UI, the REST API, and inbound webhooks alike. The annotation is present on the Ingress, but the controller-managed security group has no ingress rules at all:

```bash
kubectl get ingress n8n-ingress -n n8n \
  -o jsonpath='{.metadata.annotations.alb\.ingress\.kubernetes\.io/security-group-prefix-lists}'
# Resolve the ALB's security group as in the previous entry, then:
aws ec2 describe-security-groups --group-ids <sg-id> \
  --query 'SecurityGroups[].IpPermissions'   # returns []
```

### Cause

A security group rule that references a managed prefix list counts against the rules-per-security-group quota by the list's max-entries weight, not as one rule. The quota defaults to 60 (`L-0EA8095F`, "Inbound or outbound rules per security group"), and the controller writes each source once per listen port; the module's ALB listens on 80 and 443, so everything counts twice. The AWS-managed CloudFront origin-facing list (`pl-3b927c52` in us-east-1) has a weight of 55: alongside a single CIDR, the controller needs 2 x (55 + 1) = 112 rules and the quota stops it at 60.

The controller revokes the group's existing rules first, then fails on `AuthorizeSecurityGroupIngress` with `RulesPerSecurityGroupLimitExceeded` and retries indefinitely, leaving the group empty in between. The apply had already reported success, because the annotation itself applied cleanly; the failure exists only in the Ingress events and the controller log. Observed live against LBC v3.5.0.

```bash
kubectl describe ingress n8n-ingress -n n8n | tail -5
# Warning  FailedDeployModel ... api error RulesPerSecurityGroupLimitExceeded:
# The maximum number of rules per security group has been reached.
```

### Fix

Make the restriction fit the quota: keep 2 x (combined prefix-list weight + number of `alb_inbound_cidrs` entries) at or under it, move the ranges into `alb_inbound_cidrs`, or request an increase on `L-0EA8095F` before referencing heavy lists. Then `terraform apply`; the controller's next reconcile authorizes the rules and the ALB comes back without recreating anything. Adding rules to the group by hand does not help: the controller reverts them on the next reconcile, the same as the previous entry.

## Caller-owned Ingress fails with `namespaces "n8n" not found`

### Symptom

On the first `terraform apply` with `create_ingress = false`, your own `kubernetes_ingress_v1` (or any other namespaced resource) fails:

```text
Error: Failed to create Ingress 'n8n/my-ingress' because: namespaces "n8n" not found
```

A re-apply then succeeds, because the namespace exists by that point.

### Cause

Your resource had no dependency edge to the namespace, so Terraform scheduled it concurrently with the module rather than after it. In module versions where `output "namespace"` returned `var.namespace`, the output was a plan-time constant and consuming it created no ordering at all.

### Fix

Upgrade: `namespace` is now sourced from `kubernetes_namespace.n8n[0]` when the module creates the namespace (`create_namespace = true`, the default), so consuming it orders your resources implicitly. If you set `create_namespace = false` to deploy into a namespace you manage yourself, there is no module-owned namespace resource to order against; make sure that namespace already exists before applying this module.

Also add an explicit dependency on the whole module for anything an ALB registers targets for:

```hcl
resource "kubernetes_ingress_v1" "mine" {
  # ...
  depends_on = [module.n8n]
}
```

The namespace edge alone is not sufficient. With `wait_for_load_balancer = true`, the Ingress can otherwise be created before the Helm release has produced the Services, leaving the load balancer controller with nothing to register.

## Multi-main crash-loops after a rolling restart, Helm stuck in `pending-rollback`

### Symptom

After a Helm upgrade, a node rotation, or any other rolling restart of the main
pods, fresh main pods crash-loop. Logs show a license failure at init time,
typically one of:

- `feat:multipleMainInstances` reported as unavailable/disabled even though
  the license includes it.
- A license error surfacing from the S3 binary data feature gate on a pod
  that never previously had trouble with it.
- Running `n8n license:info` (or inspecting the license cert row in Postgres)
  shows `entitlements=0` / an empty cert, even though the license key is
  correct and was working moments before.

With `n8n_helm_atomic = true`, the failed rollout triggers an automatic
rollback, and the rollback itself times out waiting for pods that never
become ready. The release is left in `pending-rollback`, and any further
`helm upgrade` or `terraform apply` fails immediately because Helm refuses
to act on a release in that state. With `n8n_helm_atomic = false` (the
default), the apply fails at `n8n_helm_timeout` and the release is left
`failed` with the crash-looping pods in place; apply the fix below and
apply again.

### Cause

n8n's upstream default for `N8N_LICENSE_DETACH_FLOATING_ON_SHUTDOWN` is
`true`. In a multi-main deployment (`n8n_main_hpa_min_replicas > 1`, the module
default) the elected leader main detaches its floating license entitlement
when it shuts down, which zeroes the shared floating cert row in the
database. A fresh main pod starting during the leaderless window comes up as
a follower, never renews the license on init, reads the zeroed cert, fails
the init-time license gate, and crash-loops. Root-caused in
[issue #49](https://github.com/n8n-io/terraform-aws-n8n/issues/49), observed
on n8n 2.30.5 and 2.30.6.

All mains share the same device fingerprint, so detaching on shutdown is
unnecessary: a single floating seat is reused across restarts rather than
released and re-acquired.

### Fix

Module versions with `n8n_license_detach_floating_on_shutdown` default this
to `false`, overriding n8n's own default, which prevents the crash-loop from
recurring. If you are already on a module version with the input, confirm it
is not overridden to `true` unless you deliberately run a single main
(`n8n_main_hpa_min_replicas = 1`).

### Recovery from a stuck `pending-rollback` release

1. Find the Helm release secret Kubernetes is stuck on:

   ```bash
   kubectl -n <namespace> get secrets -l owner=helm,name=<release> \
     --sort-by=.metadata.creationTimestamp
   ```

2. Delete the newest one (the pending revision), not older successful
   revisions:

   ```bash
   kubectl -n <namespace> delete secret sh.helm.release.v1.<release>.v<N>
   ```

3. Re-apply (`terraform apply` or `helm upgrade`) with
   `n8n_license_detach_floating_on_shutdown = false` in effect. Helm treats
   the release as available for a new revision once the pending secret is
   gone.

4. Optionally force a license renewal on a running main pod once the release
   is healthy again, to confirm the cert is no longer zeroed:

   ```bash
   kubectl exec -n <namespace> <main-pod> -c n8n-main -- n8n license:info
   ```

## Single-main Deployment stuck with extra main pods after a failed switch to `n8n_main_hpa_min_replicas >= 2`

### Symptom

You raised `n8n_main_hpa_min_replicas` from 1 to 2 or more, the new main pods
crash-looped (typically `Your license does not allow for
feat:multipleMainInstances` on a Business-tier key), and after about ten
minutes `terraform apply` failed with `Upgrade failed: release n8n failed, and
has been rolled back due to atomic being set` (with `n8n_helm_atomic = true`). Helm reports the rollback as
`deployed` and `terraform plan` shows no changes, but the namespace does not
match: `kubectl get deployment n8n-main` shows `replicas: 1` and `Recreate`,
while `kubectl get rs` shows two active ReplicaSets, one still running two
old-template mains and one with the crash-looping pod. Nothing changes for as
long as you wait, and the two running mains both act as leader
(`Detected 2 instances claiming leader role`), so scheduled workflows can run
twice.

### Cause

The rollback changed the replica count and the strategy at the same
moment two ReplicaSets were active. Kubernetes' Deployment controller then
treats every sync as a scaling event because the ReplicaSets'
`deployment.kubernetes.io/desired-replicas` annotations are stale, and its
scaling path only knows how to reconcile more than one active ReplicaSet for
`RollingUpdate` (proportional scaling). For `Recreate` it returns without
doing anything, never refreshes the annotations, and never reaches the
rollout path. This is the same mechanism as
[kubernetes/kubernetes#135483](https://github.com/kubernetes/kubernetes/issues/135483),
which upstream closed as not planned. Reproduced twice on EKS 1.35 while
verifying #117.

### Fix

Scale the stale ReplicaSet to zero by hand. With a single active ReplicaSet
left, the controller reconciles it to the Deployment's replica count and
refreshes the annotations:

```bash
kubectl -n <namespace> get rs -l app.kubernetes.io/component=main \
  -o custom-columns=NAME:.metadata.name,DESIRED:.spec.replicas,REV:.metadata.annotations.deployment\\.kubernetes\\.io/revision
# Scale the ReplicaSet with the crash-looping pods (the highest revision) to 0:
kubectl -n <namespace> scale rs <replicaset> --replicas=0
```

Within a few seconds the remaining ReplicaSet drops to one pod. Then fix the
cause (keep `n8n_main_hpa_min_replicas = 1` on a Business-tier key, or
activate a license carrying `feat:multipleMainInstances`, see
`docs/upgrading-n8n.md` for the `license:clear` step) before applying again.

## Pods stay `Pending` with `Insufficient cpu` and the node group never grows

### Symptom

Some n8n pods never schedule. `kubectl describe pod` reports:

```text
0/6 nodes are available: 6 Insufficient cpu
```

The Cluster Autoscaler adds no nodes, and its logs say the node group is already
at its maximum size. It usually shows up during a rolling update, which stalls
while the surging ReplicaSet competes for the same exhausted CPU.

### Cause

An autoscaler ceiling is set above what the node group can ever schedule. The
HPAs and KEDA scale toward their maxima regardless of whether the nodes exist,
and the Cluster Autoscaler stops at `node_max`. Confirm with:

```bash
# What the autoscalers are aiming for
kubectl -n <namespace> get hpa
kubectl -n <namespace> get scaledobject

# What the nodes can actually give
kubectl get nodes -o custom-columns='NODE:.metadata.name,ALLOCATABLE_CPU:.status.allocatable.cpu'
kubectl describe node <node> | sed -n '/Allocated resources/,/^Events/p'
```

### Fix

Size the three coupled input groups together: the autoscaler ceilings, the
per-pod CPU requests, and `node_instance_type` × `node_max`. While
`n8n_worker_keda_pause = true`, a `n8n_worker_keda_paused_replica_count`
above `n8n_worker_keda_max_replicas` takes the place of the worker ceiling. See
[README.md → Sizing autoscaling against node capacity](../README.md#sizing-autoscaling-against-node-capacity)
for the arithmetic and the per-node rule of thumb.

The module warns about this at plan time, so `terraform plan` will already be
reporting `Warning: Check block assertion failed` with the two numbers. Module
versions up to 0.2.0 defaulted `n8n_main_hpa_max_replicas` to `20` and
`n8n_webhook_hpa_max_replicas` to `50`, neither of which fits the default node
group; upgrading lowers both to values that do.

## `terraform destroy` hangs on namespace or finalizers

See [destroy-cleanup.md](./destroy-cleanup.md).

## Webhook processor HPA thrashes, or pods OOMKill, with `n8n_reinstall_missing_packages = true`

### Symptom

With `n8n_reinstall_missing_packages = true`, every pod runs npm installs at
boot, and n8n rebroadcasts installs to all pods via pubsub, so during a
rolling restart every pod installs repeatedly. Against the webhook
processor's defaults (`n8n_webhook_cpu_request = "300m"`,
`n8n_webhook_cpu_limit = "800m"`, `n8n_webhook_memory_limit = "1Gi"`) this
produces two distinct failure modes:

1. **CPU:** installs burn 800-1000m per pod, 200-300% of the 300m request.
   The CPU-based `n8n_webhook` HPA (`scaling.tf`) reads that as sustained
   high utilization and scales up on every rollout: each new pod boots,
   installs, and broadcasts, keeping utilization above target and feeding
   back into further scale-up until capacity runs out.
2. **Memory:** concurrent installs plus the n8n baseline exceed the memory
   limit. Pods get OOMKilled (exit 137) mid-install, restart, reinstall, and
   broadcast again — a self-feeding crash loop. Interrupted installs can also
   leave corrupted package directories behind (`ENOTEMPTY`,
   `tar: invalid magic`), which persist because the packages directory lives
   on the pod's ephemeral filesystem.

`terraform plan`/`apply` surfaces a warning for this specific combination via
the `webhook_resources_sized_for_reinstall_missing_packages` check in
`scaling.tf`.

### Cause

`n8n_reinstall_missing_packages` is sized for the general case (occasional
reinstall of a handful of packages), not for the CPU/memory burst every pod
produces simultaneously during a rolling restart. The module's webhook
processor defaults predate that toggle's production cost.

### Fix

Raise the webhook processor's requests and limits above the module defaults.
One operator's stable production values, reported in
[issue #52](https://github.com/n8n-io/terraform-aws-n8n/issues/52):

```hcl
n8n_webhook_cpu_request    = "800m"
n8n_webhook_cpu_limit      = "1500m"
n8n_webhook_memory_request = "1Gi"
n8n_webhook_memory_limit   = "2Gi"
```

Optionally also widen `n8n_webhook_hpa_scale_up_stabilization_window_seconds`
(default `0`, matching the Kubernetes API's own default) so a short boot-time
CPU spike doesn't immediately trigger a scale-up:

```hcl
n8n_webhook_hpa_scale_up_stabilization_window_seconds = 300
```

If pods already have corrupted package directories from an interrupted
install, a rolling restart after raising the resources above resolves it —
n8n rewrites the directory from scratch on the next successful install.

## `terraform plan` fails with `Get "http://localhost/...": connect: connection refused` on `create_eks = false`

### Symptom

On a deployment that has already applied once with `create_eks = false`, a
later `terraform plan` fails while refreshing Kubernetes resources:

```text
Error: Get "http://localhost/api/v1/namespaces/n8n": dial tcp [::1]:80: connect: connection refused

  with module.n8n.kubernetes_namespace.n8n[0],
```

The first apply worked. The error appears only once Kubernetes resources
exist in state AND some other change is pending in the same configuration,
upstream of the existing cluster.

### Cause

On the `create_eks = false` path, the module's `cluster_endpoint` /
`cluster_certificate_authority_data` / `cluster_name` outputs resolve through
`data.aws_eks_cluster.existing`. Terraform defers a data source read to apply
time whenever anything it depends on has a pending change, and in a
configuration where the existing cluster is itself a Terraform resource (as
in `examples/customer-managed-cluster`), any planned change to something that
cluster depends on is enough. A subnet tag update on the cluster's VPC
deferred the read exactly this way, confirmed live. Deferred, the module
outputs are unknown at plan time, and the kubernetes provider treats the
unknown `host` as unset and falls back to `localhost` when refreshing
resources already in state.

### Fix

Apply the pending upstream change on its own first, then plan normally. With
no pending change left upstream of the cluster, the data source reads at plan
time again and the providers get real endpoints:

```bash
terraform apply -target=module.vpc   # or whatever carries the pending change
terraform plan                       # now refreshes against the real cluster
```

Do NOT reach for `-refresh=false` to get past the refresh error. A plan that
skips refresh does not reflect the real state of the cluster or the account,
so it is not one to apply. In a live test it also left `aws_caller_identity`
unread at plan time. On module versions before the fix for the S3 bucket
replacement, that made the generated S3 bucket name unknown and the plan
destroyed and recreated the bucket holding n8n's binary execution data (the
plan was discarded unapplied). The module now ignores that unknown name, so
the bucket is no longer replaced.

## LBC fails with `couldn't auto-discover subnets: ... are tagged for other clusters`, deploying a second stack into a VPC another n8n deployment already uses

### Symptom

`helm_release.lbc` (or the standalone `aws-load-balancer-controller` release
on an existing cluster) fails to provision an ALB for the module-managed
Ingress, with:

```text
couldn't auto-discover subnets: unable to resolve at least one subnet.
Evaluated 2 subnets: 2 are tagged for other clusters, and 0 have
insufficient available IP addresses
```

This shows up specifically when reusing another deployment's VPC/subnets,
for example pointing `redis_host` at another module-managed deployment's
real ElastiCache endpoint (ElastiCache is VPC-scoped, unlike S3's IAM-based
cross-account/cross-VPC access, so sharing that layer means sharing the VPC
too). Confirmed live for this module.

### Cause

The AWS Load Balancer Controller's own subnet auto-discovery looks for
`kubernetes.io/role/elb` / `kubernetes.io/role/internal-elb` tags, but a
subnet already carrying `kubernetes.io/cluster/<other-cluster-name>=shared`
(which every EKS-managed VPC module sets, including this module's own
examples) is treated by LBC as **ineligible for this cluster**, not
shareable, even though it still carries the role tags LBC's own docs
describe as sufficient on their own.

### Fix

Bypass auto-discovery entirely rather than re-tagging the other
deployment's already-running subnets, via `ingress_annotations`:

```hcl
ingress_annotations = {
  "alb.ingress.kubernetes.io/subnets" = "subnet-0123456789abcdef0,subnet-0fedcba9876543210"
}
```

## Two n8n deployments sharing one external Redis interfere with each other's workflow activation

### Symptom

Activating a workflow on one deployment fails with `webhook not
registered`, even immediately after a fresh `terraform apply` and even
after repeated activate/deactivate retries, while a second, independent
n8n deployment elsewhere is live and pointed at the **same** Redis (e.g.
via `create_elasticache = false` + `redis_host` pointed at another module-
managed deployment's real ElastiCache endpoint).

### Cause

n8n's scaling-mode pub/sub command channel (`<prefix>:n8n.commands`,
prefixed by `N8N_REDIS_KEY_PREFIX`, which defaults to `"n8n"` for every
deployment) is not scoped per deployment. One deployment's
`add-webhooks-triggers-and-pollers` broadcast is received by every other
main pod subscribed to that same channel on the same Redis, each of which
looks the workflow up in *its own* database, fails to find it, and
publishes a `display-workflow-activation-error` back onto the same shared
channel, which is what breaks the *other* deployment's own activation.
Confirmed live by subscribing to the channel directly and matching the
broadcasting pod's `senderId` against the other deployment's own pod name.
This has nothing to do with which deployment created the Redis: it affects
any two n8n installs (from this module or otherwise) sharing one Redis
instance, module-managed ElastiCache instances are exempt only because each
one is dedicated to a single deployment by default.

### Fix

Set `redis_key_prefix` to a distinct value on every deployment that shares
a Redis instance with another:

```hcl
redis_key_prefix = "tenant-a" # a different value on every deployment sharing this Redis
```

This scopes both `N8N_REDIS_KEY_PREFIX` and the Bull queue's own key prefix
(`QUEUE_BULL_PREFIX`) to the value given, and keeps KEDA's queue-depth
triggers reading from the matching, non-default queue keys. Leave it unset
on the module-managed ElastiCache path (`create_elasticache = true`, the
default): each such instance is already dedicated to one deployment, so
there's nothing to scope.
