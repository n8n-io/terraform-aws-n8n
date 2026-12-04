# Worker pools example

Sizing-equivalent to [`small`](../small/) apart from `node_max` and `db_instance_class`, with one topology change: three labelled **worker pools** run beside the chart's own unlabelled worker deployment, each with its own replica bounds, sizing and autoscaler.

`node_max` goes from small's 6 to 8. Pools are additional autoscalers on the same node group rather than a redistribution of the ceilings already there, so their pods have to fit alongside the main, default-worker and webhook maxima. See the comment on `node_max` in `main.tf` for the arithmetic.

`db_instance_class` goes from small's `db.t3.small` to `db.t3.medium` for the same reason: each pool pod is another n8n process with its own database connection pool. See the comment on `db_instance_class` in `main.tf`.

> **Budget database connections before raising these ceilings.** Node capacity is not the only thing extra pools consume. Every n8n process opens up to `db_postgresdb_pool_size` connections (default 9), so the ceiling here is roughly 6 main + 10 default worker + 4 webhook + 10 pool pods, about 30 processes, or ~270 connections. [`small`](../small/)'s `db.t3.small` was measured at 191 `max_connections` on PostgreSQL 18.6, of which 184 are usable by n8n after the superuser and RDS-internal reserves. Small's own 180 fits, but these three pools do not, so this example runs `db.t3.medium`. Its table entry (450 less the same 7 reserved slots) is the formula against nominal memory and has not been measured; the live value is likely lower, so confirm the live connection budget (`SHOW max_connections`, reserved connections, and other clients). If you raise any ceiling further, recheck the budget: the module warns at plan time when the ceilings exceed its budget (for unmeasured classes, silence does not prove they fit), and the fixes are a larger `db_instance_class`, a lower `db_postgresdb_pool_size`, or PgBouncer in front. At the replica floors this example actually runs at, the draw is a small fraction of that.

n8n's worker pools pin a project's executions to a named set of workers. A worker started with `N8N_WORKER_POOL_NAME=<name>` stops consuming the default `jobs` Bull queue and consumes `jobs-<name>` instead; a project assigned to that pool has its executions enqueued there. Assign a project to a pool in the n8n UI under **Project, Settings, Worker Pools**.

Use this example when some executions need different hardware or isolation: heavier jobs on bigger workers, or one team's projects kept off the shared pool.

> **Early Alpha, subject to change without notice.** Worker pools are an alpha n8n feature, and the chart side that renders them (`queueMode.workerGroups`) is merged to a preview branch, not released. This example, the module's `n8n_worker_pools` input, and the guidance below may all change to track either upstream feature. What it needs today:
>
> - **n8n 3.x** on the image. n8n 2.39.0 is the first release that reads `N8N_WORKER_POOLS_ENABLED` and `N8N_WORKER_POOL_NAME`, but chart 2.x needs n8n 3.x, so the module rejects any `n8n_image_tag` below 3.0 at plan. A preview chart's own default image may be older, so pin `n8n_image_tag` to an n8n 3.x version rather than trusting it.
> - **A licence carrying `feat:workerPools`.** Without it a worker started with `N8N_WORKER_POOL_NAME` exits 1 with `worker pools are not licensed`, every pool pod crash-loops, and the Helm release fails its wait, so the apply fails (and Helm rolls back an upgrade or uninstalls a first install if `n8n_helm_atomic = true`). Measured on n8n 2.39.0 against a key that lacked it: the default worker, mains and webhook pods were all healthy and only the pool pods died. Terraform cannot see entitlements at plan, so the log line is the diagnosis: `kubectl -n n8n logs -l n8n.io/worker-pool=<pool> -c n8n-worker --previous | grep licensed`. If the entitlement is **added to a key that has already activated**, the pods keep loading the old certificate cached in the database (`settings` table, key `license.cert`) and keep failing. Delete that row and restart the n8n deployments so each process re-activates; a `terraform apply` alone does not clear it.
> - **A chart 2.x build that renders `queueMode.workerGroups`.** No published chart carries it (neither 1.16.0, the last 1.x release, nor 2.0.0-rc.1 or 2.0.0 does); the feature is [n8n-io/n8n-hosting#189](https://github.com/n8n-io/n8n-hosting/pull/189), merged to the chart's `preview/worker-pools` branch, which predates chart 2.0's `env.shared`/`env.worker` model and has not been rebased onto it. A pre-2.0 build of that branch (e.g. `1.11.0-preview.workerpools.1`) ignores the `env.shared`/`env.worker` values this module sends, so n8n would start unconfigured; the module's automatic prerelease exemption therefore also requires chart major 2 or higher, and rejects a pre-2.0 preview at plan time (only a prerelease tagged `preview.*` is exempt from the "no numbered release is trusted" rule, see below). **No chart 2.x build of `preview/worker-pools` exists yet, so this example cannot currently be deployed** until upstream rebases that branch onto main. `n8n_chart_version` stays a required input of this example so you cannot apply it without noticing; see "Getting a chart that renders pools" below for the (currently blocked) path and how to tell when it unblocks.
>
> Treat this example as non-production until all three are released.

## What it creates

- Everything [`small`](../small/) creates: VPC, ACM certificate with Route53 validation, EKS, RDS PostgreSQL, ElastiCache Redis, S3, the controllers, and the n8n Helm release
- Three additional worker Deployments (`n8n-worker-heavy`, `n8n-worker-secteam`, `n8n-worker-itop`), each with its own KEDA `ScaledObject` of the same name watching that pool's own `jobs-<name>` queue. **Only with a chart that renders `queueMode.workerGroups`**; an older chart accepts the key and renders none of this, which is the failure [`verify-worker-pools.sh`](../../tests/scripts/verify-worker-pools.sh) exists to catch.
- `N8N_WORKER_POOLS_ENABLED` across mains, workers and webhook pods, emitted automatically because pools are declared

## The pool topology

Defined in [`main.tf`](./main.tf) as a local rather than a variable, since the topology is the point of the example rather than a knob (a local is also reachable from the example's tests, where a literal at the module call site would not be):

| Pool | Replicas | Concurrency | Sizing | Why |
|---|---|---|---|---|
| *(unlabelled)* | 1 to 10 | module default | module default | Serves the default `jobs` queue for every unpinned project |
| `heavy` | 1 to 4 | 5 | 1-2 vCPU, 2-4 GiB | Heavier executions, fewer jobs per worker. Same t3.xlarge nodes as everything else; bigger requests, not different hardware |
| `secteam` | 1 to 3 | module default | module default | Isolation for one team's projects |
| `itop` | 0 to 3 | module default | module default | Scales to zero when idle |

A pool with no live workers is not an error. A job routed to it waits on the pool's queue and KEDA scales the pool up (0 to 1 in one polling interval, measured), so `itop` costs nothing while idle. The catch is assignment: a project can only be pinned to a pool that currently has a registered worker, so a pool that starts life at 0 has to be raised to 1 once for the assignment. See step 4 of the end-to-end test.

Pool names are lowercase letters, digits and hyphens, 1 to 43 characters, starting and ending alphanumeric. The 43 comes from KEDA by way of the chart: the pool's ScaledObject is named `n8n-worker-<name>`, KEDA caps that at 54 characters because it doubles as a label value and as part of the generated HPA's name, and the chart fails the render past it. The chart's own schema allows 53, but that only holds for a shorter release name than the module's fixed `n8n`, so the module enforces the tighter figure and a name cannot pass plan and fail at apply. The module rejects anything else at plan time, because n8n itself only logs a warning for a bad name and then starts the worker on the default queue, which leaves a Ready pod quietly serving the wrong jobs. `default` is rejected too: it would mean a queue named `jobs-default`, which is not the real default queue.

## Prerequisites

- A Route53 hosted zone for the parent domain (e.g. `example.com` if `n8n_domain = n8n.example.com`). Note its zone ID.
- An n8n Enterprise licence carrying `feat:workerPools`. For a multi-main deployment (the default) it also needs `feat:multipleMainInstances`; set `n8n_main_hpa_min_replicas = 1` to run single-main on a Business-tier licence, as `small` allows.
- A chart 2.x build that renders `queueMode.workerGroups`, reachable from both your workstation and the cluster. **None exists today**: the official preview build, `1.11.0-preview.workerpools.1`, predates chart 2.0's `env.shared`/`env.worker` model and no longer qualifies (see the callout above), and `preview/worker-pools` has not been rebased onto that model. See the next section for how a 2.x build would be produced once that happens, or a registry you control otherwise.
- `helm` 3.8+ on your workstation, to confirm the pinned chart resolves before applying (and, on the private-mirror fallback, to package and push it yourself; add the AWS CLI for that path).

## Getting a chart that renders pools

Skip this section, and pin your released chart directly with `n8n_worker_pools_chart_verified = true`, once you have confirmed your target chart renders `queueMode.workerGroups` on the chart 2.0 env model -- today that means either a private mirror you have built and checked yourself, or an upstream release once one carries the feature ([n8n-io/terraform-aws-n8n#125](https://github.com/n8n-io/terraform-aws-n8n/issues/125) tracks the eventual automatic floor for the latter).

**This path is currently blocked.** [n8n-io/n8n-hosting#191](https://github.com/n8n-io/n8n-hosting/pull/191) registered a `Preview chart` GitHub Action on `main` that packages the `preview/worker-pools` branch (carrying [#189](https://github.com/n8n-io/n8n-hosting/pull/189)) and pushes a prerelease build to `oci://ghcr.io/n8n-io/n8n-helm-chart`, this module's own default `n8n_chart_repository`, but `preview/worker-pools` is still based on the chart's pre-2.0 tree, so every build it can publish today (e.g. `1.11.0-preview.workerpools.1`) predates the `env.shared`/`env.worker` model and fails this module's chart-version guard. The commands below are kept for when upstream rebases that branch onto main and a chart 2.x build (e.g. `2.0.0-preview.workerpools.1`) becomes possible; until then, dispatching the workflow or packaging the branch yourself still only produces a chart this module rejects.

Once a chart 2.x build exists, dispatch it the same way:

```bash
# From the GitHub UI: Actions -> Preview chart -> Run workflow, ref preview/worker-pools.
# Equivalent via the CLI:
gh workflow run preview-chart.yml --repo n8n-io/n8n-hosting --ref preview/worker-pools \
  -f build=1 -f repository=oci://ghcr.io/n8n-io/n8n-helm-chart
```

That would publish e.g. `n8n-2.0.0-preview.workerpools.1` (bump `build` for a later attempt; the workflow rejects re-pushing an existing version). Confirm it landed, then pin it:

```bash
helm show chart oci://ghcr.io/n8n-io/n8n-helm-chart/n8n --version 2.0.0-preview.workerpools.1 | head -5
```

```hcl
n8n_chart_version = "2.0.0-preview.workerpools.1"   # n8n_chart_repository stays at its default
n8n_image_tag      = "3.4.1"
```

**No write access to n8n-io/n8n-hosting?** Package the chart yourself from the feature branch and push it to a registry you control instead -- subject to the same blocker above: the branch itself has to carry a chart 2.x `Chart.yaml` before this produces anything the module accepts. The node group's IAM role pulls from same-account ECR without any extra configuration, and the Helm provider on your workstation authenticates with the usual `helm registry login`. **The module's chart-version guard checks only the version string you pass in `helm package --version`:** it does not inspect what the packaged chart actually renders, so a `2.x` prerelease version stamped onto a branch that still predates the chart 2.0 env-model rewrite passes the guard and `terraform plan` just as a correctly-rebased branch would. Confirm the branch is actually rebased onto that env model -- step 2's rendered output below should show `env.shared`/`env.worker` ConfigMaps, not the old `config.extraEnv` list, and step 5 should show the pushed chart's metadata matching that rendering -- before pushing or pinning `n8n_chart_version` to it.

```bash
AWS_REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
CHART_VERSION="2.0.0-preview.workerpools.1"   # base version of the branch's Chart.yaml, plus a prerelease suffix; must be major 2 or higher

# 1. Check out the branch (#189 is merged into it, not a standalone PR head anymore).
git clone https://github.com/n8n-io/n8n-hosting.git /tmp/n8n-hosting
cd /tmp/n8n-hosting
git checkout preview/worker-pools

# 2. Lint and render once locally, with this example's values shape, before pushing.
#    The kind counts below only prove workerGroups rendered the Deployments
#    and scalers; they say nothing about chart 2.0's env model. Grep the
#    rendered output for the worker ConfigMap too: on chart 2.0 this is
#    where env.shared/env.worker land (loaded into pods via envFrom), so
#    its absence means the branch still predates the 2.0 env model even
#    though its Chart.yaml says major 2.
helm lint charts/n8n -f charts/n8n/ci/workerGroups-values.yaml
helm template n8n charts/n8n -f charts/n8n/ci/workerGroups-values.yaml \
  | grep -E '^kind: (Deployment|ScaledObject)$' | sort | uniq -c
helm template n8n charts/n8n -f charts/n8n/ci/workerGroups-values.yaml \
  | grep -A5 '^kind: ConfigMap$' | grep -B5 'name: n8n-worker'

# 3. Package with a prerelease version tagged "preview.*". The module's
#    chart-version check takes that specific tag at your word -- any other
#    prerelease ("-rc.<N>", "-beta.N", "-alpha.N") or a numbered version
#    does not qualify for the automatic exemption and needs
#    n8n_worker_pools_chart_verified = true instead.
helm package charts/n8n --version "$CHART_VERSION" --destination /tmp/chart-pkg

# 4. Push to ECR. The OCI path is <registry>/<repo>/<chart name>, so the ECR
#    repository is named n8n-helm-chart/n8n and the module is pointed at the
#    parent path, exactly as it is for the public ghcr.io default.
aws ecr create-repository --repository-name n8n-helm-chart/n8n --region "$AWS_REGION" >/dev/null 2>&1 || true
aws ecr get-login-password --region "$AWS_REGION" | helm registry login --username AWS --password-stdin "$REGISTRY"
helm push "/tmp/chart-pkg/n8n-$CHART_VERSION.tgz" "oci://$REGISTRY/n8n-helm-chart"

# 5. Confirm the module will find it. This only prints the chart's
#    metadata (name, version, description) -- it does not prove the chart
#    renders queueMode.workerGroups on the chart 2.0 env model; step 2's
#    rendered output is what proves that.
helm show chart "oci://$REGISTRY/n8n-helm-chart/n8n" --version "$CHART_VERSION" | head -5
```

Then in `terraform.tfvars`:

```hcl
n8n_chart_version    = "2.0.0-preview.workerpools.1"
n8n_chart_repository = "oci://123456789012.dkr.ecr.us-east-1.amazonaws.com/n8n-helm-chart"
n8n_image_tag        = "3.4.1"
```

The `helm registry login` is per workstation session; if a later `terraform apply` fails with `unauthorized` on the chart pull, run step 4's login line again. ECR tokens last 12 hours.

`CHART_VERSION` above is suffixed with a "preview.*" prerelease tag so the
module's guard takes it at its word without any extra input. If you would
rather package and distribute this internally under a real numbered
version (dropping the `-preview.workerpools.1` suffix from `CHART_VERSION`,
step 3's `--version`, and both `terraform.tfvars` snippets), add
`n8n_worker_pools_chart_verified = true` to `terraform.tfvars` alongside
it: that is the one thing this guard cannot infer from a numbered version
string, so it has to be an explicit attestation that you have already run
steps 2 and 5 successfully against that exact chart.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars and set n8n_domain, route53_zone_id, n8n_license_key,
# n8n_chart_version and n8n_image_tag (n8n_chart_repository too, only if you're
# not using the module's default oci://ghcr.io/n8n-io/n8n-helm-chart).

terraform init
terraform plan    # fails unless n8n_chart_version is a chart 2.x prerelease tagged "preview.*" (a "-rc.<N>", "-beta.N", or "-alpha.N" build does not qualify; neither does a numbered release) or n8n_worker_pools_chart_verified = true is set; it also fails if n8n_image_tag is below 3.0
terraform apply
```

## Verifying the pools

Run the scripted check first. It reads `worker_pool_names` and `namespace` from this example's outputs and counts what the cluster actually has against them, which is the one check that catches a chart that ignored `queueMode.workerGroups`:

```bash
../../tests/scripts/verify-worker-pools.sh
```

It asserts, per pool: the `n8n-worker-<pool>` Deployment exists and carries the `n8n.io/worker-pool` label; the ScaledObject of the same name exists and targets that Deployment; the ScaledObject is `READY=True` and its triggers watch `bull:jobs-<pool>:wait` / `:active` with the same TLS and AUTH metadata the default worker's triggers carry; running pool pods have `N8N_WORKER_POOL_NAME` set; the main Deployment has `N8N_WORKER_POOLS_ENABLED=true`; and KEDA's external metric for the pool's queue resolves. It also fails if the cluster has pool Deployments the outputs do not list.

By hand, the same thing. Every command below names the `n8n` namespace explicitly, including the `namespaces/n8n/` segment of the raw metrics URLs: this example does not expose the module's `namespace` input, so that is the only namespace it deploys to. If you adapt these commands for a root module that does set it, replace both.

```bash
eval "$(terraform output -raw kubectl_config_command)"

# One Deployment and one ScaledObject per pool. The chart labels them
# component=worker-group (not worker: the default worker's selector is
# immutable and must not match pool pods) and n8n.io/worker-pool=<name>.
kubectl -n n8n get deploy,scaledobject -l app.kubernetes.io/component=worker-group

# The pool name reached the pods.
kubectl -n n8n get pods -l n8n.io/worker-pool=heavy \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[?(@.name=="n8n-worker")].env[?(@.name=="N8N_WORKER_POOL_NAME")].value}{"\n"}{end}'
```

The pools also appear in the n8n UI under **Settings, Workers**, which shows each worker's pool and queue, and in a project's **Worker Pools** settings once a worker for that pool is running.

### An end-to-end execution on a pool

The scripted check proves the topology exists; this proves routing. Nothing in the module can do it for you because assigning a project to a pool is a UI (or internal API) action, not a Terraform one.

1. In n8n, open a project, then **Settings, Worker Pools**, and assign it to `heavy`.
2. Create a trivial workflow in that project (Manual Trigger, then a Wait node of ~20 seconds so it stays visible) and run it.
3. While it runs, the execution should be on a `heavy` pod and nowhere else:

   ```bash
   # The heavy pool picked it up: one of these pods logs the execution id.
   kubectl -n n8n logs -l n8n.io/worker-pool=heavy -c n8n-worker --since=2m | grep -i 'execution'

   # The default workers did not.
   kubectl -n n8n logs -l app.kubernetes.io/component=worker -c n8n-worker --since=2m | grep -i 'execution' || echo "default workers idle, as expected"

   # The queue depth KEDA scales heavy on (0 once the worker has taken the job).
   kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/n8n/s0-redis-bull-jobs-heavy-wait?labelSelector=scaledobject.keda.sh/name=n8n-worker-heavy"
   ```

4. Scale-from-zero, using `itop`. Measured on this example: the job waits on `jobs-itop` (the default queue's counter does not move), KEDA scales `n8n-worker-itop` from 0 to 1 within one 15-second polling interval, the new pod runs the execution, and the pool returns to 0 once the queue is empty. There is no fallback to the default queue. Watch it with:

   ```bash
   kubectl -n n8n get deploy n8n-worker-itop -w &
   kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/n8n/s0-redis-bull-jobs-itop-wait?labelSelector=scaledobject.keda.sh/name=n8n-worker-itop"
   ```

   **Bootstrap caveat.** A project can only be assigned to a pool that currently has a registered worker: the Worker Pools dropdown is built from the live instance registry, so a pool parked at 0 is not offered. On a fresh deployment `itop` is therefore invisible until something scales it up, and nothing will, because nothing can be routed to it. To pin a project to `itop` the first time, raise the floor briefly and drop it again once the assignment is saved; the assignment is stored per project and survives the scale-down:

   ```bash
   kubectl -n n8n patch scaledobject n8n-worker-itop --type merge -p '{"spec":{"minReplicaCount":1}}'
   # assign the project in the UI, then
   kubectl -n n8n patch scaledobject n8n-worker-itop --type merge -p '{"spec":{"minReplicaCount":0}}'
   ```

   Or set `min_replicas = 1` in `main.tf` for the first apply and lower it afterwards. Terraform will reconcile the patched ScaledObject back to the declared value on the next apply either way.

5. Negative control: unassign the project from `heavy`, run again, and confirm the execution now lands on a default worker.

### Checking a pool's autoscaler

A pool that cannot reach Redis does not crash. It sits at its `min_replicas` and the queue simply never drains, so it is worth knowing which signal actually tells you.

```bash
# READY=True is the one to trust. A scaler that cannot reach Redis reads False.
kubectl -n n8n get scaledobject

# Queue depth as KEDA sees it, per pool.
kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/n8n/\
s0-redis-bull-jobs-heavy-wait?labelSelector=scaledobject.keda.sh/name=n8n-worker-heavy"
```

Do not read `kubectl get hpa` for this. Its TARGETS column shows `<unknown>` for a KEDA-backed worker HPA whether the scaler is healthy or broken, so it gives a false alarm either way. When something is genuinely wrong, `kubectl -n keda logs -l app=keda-operator` says so in as many words, usually `connection to redis failed: i/o timeout`.

## Post-deployment

See [../../docs/post-deployment.md](../../docs/post-deployment.md) for activating your n8n Enterprise license.

## Teardown


```bash
terraform destroy
```

## Production considerations

This example is a reference deployment optimized for clean `apply` / `destroy` cycles during evaluation. The module ships with teardown-friendly defaults that you should review before promoting to production:

| Module input | Current default | Production |
|---|---|---|
| `db_backup_retention_period` | `7` | Match your RPO (up to 35 days) |
| `db_deletion_protection` | `false` | `true` |
| `db_skip_final_snapshot` | `true` | `false`, plus set `db_final_snapshot_identifier` |
| `db_delete_automated_backups` | `true` | `false` |
| `s3_force_destroy` | `true` | `false` |

These inputs are passed straight through to the module; set them in `terraform.tfvars` (or via any other variable source) to override the defaults. They no longer require wrapping or forking the module.

See [`docs/build-time-decisions.md`](../../docs/build-time-decisions.md) for the module-level settings elsewhere in the root module that are fixed at the first `terraform apply`.

<!-- The block below is auto-generated by terraform-docs. Run `terraform-docs markdown table --output-file README.md --output-mode inject .` to refresh it. -->
<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.13 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | ~> 6.0 |
| <a name="requirement_helm"></a> [helm](#requirement\_helm) | ~> 3.0 |
| <a name="requirement_kubernetes"></a> [kubernetes](#requirement\_kubernetes) | ~> 3.0 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_aws"></a> [aws](#provider\_aws) | ~> 6.0 |

## Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_n8n"></a> [n8n](#module\_n8n) | ../.. | n/a |
| <a name="module_vpc"></a> [vpc](#module\_vpc) | terraform-aws-modules/vpc/aws | ~> 5.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_availability_zones.available](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/availability_zones) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_aws_partner_attribution_tag"></a> [aws\_partner\_attribution\_tag](#input\_aws\_partner\_attribution\_tag) | Value of the aws-apn-id tag added to every taggable AWS resource this example and the module create, so AWS Partner Revenue Measurement attributes their spend to n8n. Passed to the module's aws\_partner\_attribution\_tag and merged into this example's own tags, which is how the VPC, NAT gateway and any stand-in infrastructure get it. This input owns the tag: an aws-apn-id key in tags is ignored. Set to an empty string to remove the tag from resources Terraform manages and stop new load balancers and volumes receiving it; EBS volumes that already exist keep it. Keep the default and validation in sync with the module root's variables.tf. | `string` | `"pc:26au7o6cdeh7fqdt376h9m9xk"` | no |
| <a name="input_aws_region"></a> [aws\_region](#input\_aws\_region) | AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1). | `string` | `"us-east-1"` | no |
| <a name="input_cluster_name"></a> [cluster\_name](#input\_cluster\_name) | Name for the EKS cluster. Keep to 14 characters or fewer, because the module derives an ElastiCache cluster ID of `<cluster_name>-redis`, and AWS caps ElastiCache IDs at 20 chars. Use only lowercase letters, digits and hyphens: the name is also used for the EKS cluster, which does not accept periods, and in the S3 bucket name `n8n-<cluster_name>-<id>`, which does not accept uppercase letters or underscores. The module rejects uppercase letters and underscores at plan time. | `string` | `"n8n-cluster"` | no |
| <a name="input_db_backup_retention_period"></a> [db\_backup\_retention\_period](#input\_db\_backup\_retention\_period) | Number of whole days to retain automated RDS backups. A value of 0 disables automated backups and point-in-time recovery. Passed to the module's db\_backup\_retention\_period. Leave null (the default) to use the module's default of 7 days. | `number` | `null` | no |
| <a name="input_db_delete_automated_backups"></a> [db\_delete\_automated\_backups](#input\_db\_delete\_automated\_backups) | Passed to the module's db\_delete\_automated\_backups. Leave null (the default) to use the module's teardown-friendly default of true. | `bool` | `null` | no |
| <a name="input_db_deletion_protection"></a> [db\_deletion\_protection](#input\_db\_deletion\_protection) | Passed to the module's db\_deletion\_protection. Leave null (the default) to use the module's teardown-friendly default of false. | `bool` | `null` | no |
| <a name="input_db_final_snapshot_identifier"></a> [db\_final\_snapshot\_identifier](#input\_db\_final\_snapshot\_identifier) | Passed to the module's db\_final\_snapshot\_identifier. Required when db\_skip\_final\_snapshot is false; must be left null otherwise, or the module rejects the plan. | `string` | `null` | no |
| <a name="input_db_skip_final_snapshot"></a> [db\_skip\_final\_snapshot](#input\_db\_skip\_final\_snapshot) | Passed to the module's db\_skip\_final\_snapshot. Leave null (the default) to use the module's teardown-friendly default of true. | `bool` | `null` | no |
| <a name="input_n8n_additional_domains"></a> [n8n\_additional\_domains](#input\_n8n\_additional\_domains) | Extra hostnames n8n should answer on, beyond n8n\_domain. Each is added to the module-issued ACM certificate as a subject alternative name, given a Route 53 validation record and alias A-record, and routed by the module's Ingress. Leave empty for a single hostname. | `list(string)` | `[]` | no |
| <a name="input_n8n_chart_repository"></a> [n8n\_chart\_repository](#input\_n8n\_chart\_repository) | Helm chart repository the module pulls the n8n chart from, passed to the module's n8n\_chart\_repository. The default is the module's own default, the public upstream registry, which is right both once a released chart renders pools and while using an official prerelease build published there via n8n-io/n8n-hosting's Preview chart GitHub Action. Only override this to point at a registry you control, e.g. oci://123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-helm-chart, if you packaged and pushed a preview build yourself. The node group's IAM role can pull from ECR in the same account without extra configuration; the Helm provider on your workstation needs `aws ecr get-login-password | helm registry login` first. | `string` | `"oci://ghcr.io/n8n-io/n8n-helm-chart"` | no |
| <a name="input_n8n_chart_version"></a> [n8n\_chart\_version](#input\_n8n\_chart\_version) | n8n Helm chart version to deploy, passed to the module's n8n\_chart\_version. Required by this example because the module default predates queueMode.workerGroups and would render no pools. Must also be chart major 2 or higher (e.g. 2.0.0-preview.workerpools.1), enforced by the validation below: the module requires it for every deployment, not just this example, since a chart 1.x silently ignores the chart 2.0 env.shared/env.worker values this module sends and n8n would start unconfigured. No chart 2.x build of preview/worker-pools exists yet, so this example cannot currently be deployed; pin the first release that carries the feature once it exists, or a chart 2.x prerelease build (published to n8n\_chart\_repository's default via n8n-io/n8n-hosting's Preview chart GitHub Action, or to a registry you control) once one exists. | `string` | n/a | yes |
| <a name="input_n8n_custom_extensions_path"></a> [n8n\_custom\_extensions\_path](#input\_n8n\_custom\_extensions\_path) | Absolute path inside the n8n container that n8n scans for custom nodes at startup (e.g. "/opt/n8n-nodes"). Maps to N8N\_CUSTOM\_EXTENSIONS, and is set on main, worker and webhook processor pods alike. Set this alongside n8n\_image\_repository when the custom image bakes community packages in: since n8n 1.0 the loader no longer reads the image's global node\_modules, so a plain npm install into the image is never scanned and the packages ship but never load. Nodes found here register under the package name CUSTOM, so a node installed from npm as n8n-nodes-example.myNode becomes CUSTOM.myNode and existing workflows referencing the npm-qualified type will not resolve. Leave null (the default) to omit the env var. | `string` | `null` | no |
| <a name="input_n8n_domain"></a> [n8n\_domain](#input\_n8n\_domain) | Fully-qualified domain name for n8n (e.g. n8n.example.com). The parent zone must be hosted in Route53 (pass its ID via route53\_zone\_id). | `string` | n/a | yes |
| <a name="input_n8n_execution_data_storage_mode"></a> [n8n\_execution\_data\_storage\_mode](#input\_n8n\_execution\_data\_storage\_mode) | Where n8n stores the data of each new execution. Passed to the module's n8n\_execution\_data\_storage\_mode. "database" keeps execution data in PostgreSQL; "s3" offloads it to the S3 bucket the module already creates for binary data. This example runs a db.t3.medium on the module's default 50 GB of gp2 (a 150 IOPS baseline), which leaves little room to absorb execution-data growth, so reaching for this is often cheaper than resizing the database. Requires n8n >= 2.27 (pin n8n\_image\_tag accordingly) and an Enterprise license carrying the feat:executionDataS3 entitlement, which is not the same one binary data offload uses. There is no backfill: existing executions stay readable where they were written. Read the execution data section of the root README before enabling it, in particular the durability trade-off and the S3 lifecycle constraint. | `string` | `"database"` | no |
| <a name="input_n8n_extra_ca_pem"></a> [n8n\_extra\_ca\_pem](#input\_n8n\_extra\_ca\_pem) | Passed to the module's n8n\_extra\_ca\_pem: PEM CA certificate(s) trusted by the main, worker and webhook-processor pods for outbound TLS, for a TLS-inspecting egress proxy or a private CA; task-runner sidecars are not covered. Certificates only, never a private key. Leave null (the default) to add none. See [TLS proxy guide](../../docs/tls-proxy.md). | `string` | `null` | no |
| <a name="input_n8n_extra_env"></a> [n8n\_extra\_env](#input\_n8n\_extra\_env) | Passed to the module's n8n\_extra\_env: extra environment variables for the n8n containers on every role (main, worker, webhook processor), not the task runner sidecars, e.g. HTTP\_PROXY, HTTPS\_PROXY and NO\_PROXY for an egress proxy. The module rejects names it manages. Values are stored in plaintext in Terraform state and the Helm release, so never embed credentials in a proxy URL (http://user:pass@proxy). See [TLS proxy guide](../../docs/tls-proxy.md). | <pre>list(object({<br/>    name  = string<br/>    value = string<br/>  }))</pre> | `[]` | no |
| <a name="input_n8n_image_pull_secrets"></a> [n8n\_image\_pull\_secrets](#input\_n8n\_image\_pull\_secrets) | Names of existing Kubernetes secrets of type kubernetes.io/dockerconfigjson, in the n8n namespace, that the pods authenticate to their image registry with. Leave empty (the default) unless n8n\_image\_repository points somewhere the node group's IAM role cannot already reach: a public registry and an ECR repository in this account both pull without credentials. Setting it hands ownership of the n8n ServiceAccount from the Helm chart to the module, which is how the module delivers the secrets to the pods, rather than through the chart's own top-level imagePullSecrets value, which the module leaves unset. Create and rotate the secrets yourself; the module takes names, not credentials, so none of them land in Terraform state. Cross-account ECR is the exception and should not use this: its authorization tokens expire after 12 hours, so add the node group role to the source repository's policy instead. | `list(string)` | `[]` | no |
| <a name="input_n8n_image_repository"></a> [n8n\_image\_repository](#input\_n8n\_image\_repository) | Container image repository for the n8n application, without a tag (e.g. "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n"). Leave null to use the Helm chart's own repository (docker.n8n.io/n8nio/n8n). Set this to run a custom image, for example one with community packages baked in so they are not reinstalled on every pod boot. The image must be pullable by the node group's IAM role (ECR in the same account is) or be public, otherwise name a dockerconfigjson secret in n8n\_image\_pull\_secrets, and n8n\_task\_runner\_image\_tag usually has to be set alongside it. | `string` | `null` | no |
| <a name="input_n8n_image_tag"></a> [n8n\_image\_tag](#input\_n8n\_image\_tag) | n8n application image tag to deploy (e.g. "3.4.1"). Leave null to use the selected Helm chart's default. This example requires a preview or verified custom chart, whose image default can differ from the module's pinned release. Chart 2.x needs n8n 3.x, so the module rejects a tag below 3.0 at plan; moving an existing n8n 2.x install to 3.x is one-way and a rollback needs a database restore. See the [upgrade guide](../../docs/upgrading-n8n.md#moving-from-chart-1160-to-200). | `string` | `null` | no |
| <a name="input_n8n_license_key"></a> [n8n\_license\_key](#input\_n8n\_license\_key) | n8n Enterprise license activation key. Get one at https://n8n.io/pricing | `string` | n/a | yes |
| <a name="input_n8n_main_hpa_min_replicas"></a> [n8n\_main\_hpa\_min\_replicas](#input\_n8n\_main\_hpa\_min\_replicas) | Minimum (and therefore default) replica count for n8n main pods, passed straight through to the module's own n8n\_main\_hpa\_min\_replicas. Leave null (the default) to use the module's default of 2 (multi-main, needs an Enterprise/Startup license carrying feat:multipleMainInstances). Set to 1 to run a single main pod in plain queue mode instead, which only needs a Business-tier license: n8n's multi-main leader-election gate never engages at 1 replica. Worker pools need feat:workerPools on top of either. | `number` | `null` | no |
| <a name="input_n8n_proxy_hops"></a> [n8n\_proxy\_hops](#input\_n8n\_proxy\_hops) | Passed to the module's n8n\_proxy\_hops: number of proxies in front of n8n that add an X-Forwarded-For entry (the module's own ALB counts as 1, an additional proxy or WAF that adds its own entry makes 2). At any hop count of 1 or more, a caller that bypasses the declared proxy chain can forge X-Forwarded-For and spoof its client IP, including an in-cluster caller that reaches the n8n Services directly. When a proxy sits in front of the ALB, restrict the ALB to that proxy's egress addresses with the module's alb\_inbound\_cidrs or alb\_inbound\_prefix\_list\_ids input, which this example does not pass through (add it in main.tf), and keep in-cluster callers off the n8n Services. Leave null (the default) to use the module's default of 1. See [TLS proxy guide](../../docs/tls-proxy.md). | `number` | `null` | no |
| <a name="input_n8n_task_runner_image_repository"></a> [n8n\_task\_runner\_image\_repository](#input\_n8n\_task\_runner\_image\_repository) | Container image repository for the task runner sidecar (n8nio/runners), without a tag or digest (e.g. "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-runners"). Leave null to use the Helm chart's own repository (n8nio/runners). Set alongside n8n\_image\_repository when mirroring both images into the same private registry; the two are independent. Use n8n\_task\_runner\_image\_tag for the runner tag. Private-registry pull access is granted the same way as n8n\_image\_repository, through n8n\_image\_pull\_secrets on the module-managed ServiceAccount. | `string` | `null` | no |
| <a name="input_n8n_task_runner_image_tag"></a> [n8n\_task\_runner\_image\_tag](#input\_n8n\_task\_runner\_image\_tag) | Image tag for the task runner sidecar (`n8nio/runners`). Leave null to inherit the n8n application image's tag, which is correct as long as that tag is a published n8n version. Set it to the underlying n8n version when running a custom image whose tag is not one (e.g. n8n\_image\_tag = "3.4.1-mypackages" together with n8n\_task\_runner\_image\_tag = "3.4.1"); otherwise the sidecar image cannot be pulled and every pod carrying a runner stays in ImagePullBackOff; runner placement depends on the selected preview or custom chart. | `string` | `null` | no |
| <a name="input_n8n_worker_keda_max_replicas"></a> [n8n\_worker\_keda\_max\_replicas](#input\_n8n\_worker\_keda\_max\_replicas) | Maximum worker replicas KEDA may scale the default (unlabelled) worker deployment to. | `number` | `10` | no |
| <a name="input_n8n_worker_keda_min_replicas"></a> [n8n\_worker\_keda\_min\_replicas](#input\_n8n\_worker\_keda\_min\_replicas) | Minimum worker replicas KEDA keeps running for the default (unlabelled) worker deployment. | `number` | `1` | no |
| <a name="input_n8n_worker_pools_chart_verified"></a> [n8n\_worker\_pools\_chart\_verified](#input\_n8n\_worker\_pools\_chart\_verified) | Passed to the module's n8n\_worker\_pools\_chart\_verified. Leave false for the documented path, a chart prerelease build whose tag starts with "preview." such as 2.0.0-preview.workerpools.1, which the module accepts from the version string alone. An upstream release candidate matching "-rc.<N>" (such as 2.0.0-rc.1), or a "-beta.N"/"-alpha.N" build, does NOT qualify for that automatic exemption: none of those is the tag the preview/worker-pools branch itself publishes, and main carries no queueMode.workerGroups at all regardless of its prerelease tag. Set true only when n8n\_chart\_version is a numbered build of the feature branch (or any other non-"preview." tagged build) served from a registry you control (see README.md, "Getting a chart that renders pools") and you have confirmed it renders queueMode.workerGroups on the chart 2.0 env model; the module takes that at your word and never re-checks it. | `bool` | `false` | no |
| <a name="input_route53_zone_id"></a> [route53\_zone\_id](#input\_route53\_zone\_id) | Route53 hosted zone ID for the parent of n8n\_domain (e.g. the zone for example.com if n8n\_domain = n8n.example.com). The module creates the ACM certificate, validation records, and alias A-record inside this zone. | `string` | n/a | yes |
| <a name="input_s3_force_destroy"></a> [s3\_force\_destroy](#input\_s3\_force\_destroy) | Passed to the module's s3\_force\_destroy. Leave null (the default) to use the module's teardown-friendly default of true. | `bool` | `null` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Additional AWS tags to apply to every resource this example creates. | `map(string)` | `{}` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_alb_hostname"></a> [alb\_hostname](#output\_alb\_hostname) | ALB hostname. The alias A-record for n8n\_domain is already created in Route53, so this output is informational. |
| <a name="output_db_password"></a> [db\_password](#output\_db\_password) | RDS PostgreSQL password. Back this up in a password manager. |
| <a name="output_kubectl_config_command"></a> [kubectl\_config\_command](#output\_kubectl\_config\_command) | Command to configure kubectl for this cluster. |
| <a name="output_n8n_encryption_key"></a> [n8n\_encryption\_key](#output\_n8n\_encryption\_key) | n8n encryption key. Back this up in a password manager. |
| <a name="output_n8n_url"></a> [n8n\_url](#output\_n8n\_url) | URL to access n8n once the ALB finishes provisioning (~5 min after apply). |
| <a name="output_namespace"></a> [namespace](#output\_namespace) | Kubernetes namespace n8n is deployed into. Read by tests/scripts/smoke-test.sh. |
| <a name="output_worker_pool_names"></a> [worker\_pool\_names](#output\_worker\_pool\_names) | Names of the worker pools this example declares, in declaration order. Read by tests/scripts/verify-worker-pools.sh, which counts the rendered pool Deployments and ScaledObjects against this list: the chart-predates-pools failure leaves this list non-empty and the cluster with nothing behind it, and only a live count can see that. |
<!-- END_TF_DOCS -->
