# Worker pools example

The same deployment as [`small`](../small/README.md), with three worker pools next to the default workers. A worker pool is a named set of workers with its own queue, size and autoscaler. Assign a project to a pool and its executions run only on that pool's workers.

Use it when some executions need bigger workers or must be kept apart from the shared workers.

> **Early alpha. This example cannot be deployed yet.** Worker pools are an alpha n8n feature and may change without notice. They need all of the following:
>
> - **n8n 3.x.** The module rejects an `n8n_image_tag` below 3.0.
> - **A license with `feat:workerPools`.**
> - **A chart 2.x build that renders `queueMode.workerGroups`.** No such build exists. The feature is on the chart's `preview/worker-pools` branch ([n8n-io/n8n-hosting#189](https://github.com/n8n-io/n8n-hosting/pull/189)), which is still based on chart 1.x. Until that branch is rebased onto chart 2.x, every chart it can produce is rejected by the module.

## How it differs from small

- Three extra worker Deployments, each with its own KEDA ScaledObject watching its own `jobs-<name>` queue.
- `node_max` is 8, not 6. The pools' pods are added on top of the existing main, worker and webhook maximums.
- `db_instance_class` is `db.t3.medium`, not `db.t3.small`. Every n8n pod opens up to `db_postgresdb_pool_size` database connections (default 9). About 30 pods at their maximums need about 270 connections, more than `db.t3.small` allows. The `db.t3.medium` limit is an estimate, so check `SHOW max_connections` on the instance.
- `n8n_chart_version` is a required input.

If you raise any pool's maximum, recheck the database connection budget. Run `SHOW max_connections` on the database, and use a larger `db_instance_class`, a lower `db_postgresdb_pool_size`, or PgBouncer if the pods no longer fit.

## The pools

The pools are defined as a local in [`main.tf`](./main.tf):

| Pool | Replicas | Concurrency | Sizing | Purpose |
| --- | --- | --- | --- | --- |
| Default (no name) | 1 to 10 | Module default | Module default | Runs every project not assigned to a pool |
| `heavy` | 1 to 4 | 5 | 1 to 2 vCPU, 2 to 4 GiB | Heavier executions, fewer per worker |
| `secteam` | 1 to 3 | Module default | Module default | Isolates one team's projects |
| `itop` | 0 to 3 | Module default | Module default | Scales to zero when idle |

Pool names are 1 to 43 characters: lowercase letters, digits and hyphens, starting and ending with a letter or digit. `default` is not allowed.

A job for a pool with no running workers waits on the pool's queue until KEDA starts a worker. It does not fall back to the default workers.

## Prerequisites

- A Route 53 hosted zone, as for `small`.
- An n8n license with `feat:workerPools`. The default multi-main setup also needs `feat:multipleMainInstances`. Set `n8n_main_hpa_min_replicas = 1` to run one main on a Business license.
- A chart that renders worker pools, reachable from your workstation and the cluster. See the next section.
- `helm` 3.8 or later.

## Get a chart that renders pools

This section applies once the `preview/worker-pools` branch carries chart 2.x.

The module checks only the chart version string:

- It accepts a 2.x prerelease whose tag starts with `preview.`, such as `2.0.0-preview.workerpools.1`.
- It rejects every other version, including `-rc.N`, `-beta.N`, `-alpha.N` and numbered releases, unless you set `n8n_worker_pools_chart_verified = true`. Set that only after you have rendered the chart and seen the pool Deployments.

An older chart accepts the pool values and renders nothing, so always check the render.

### From the official preview build

```bash
gh workflow run preview-chart.yml --repo n8n-io/n8n-hosting --ref preview/worker-pools \
  -f build=1 -f repository=oci://ghcr.io/n8n-io/n8n-helm-chart

# Confirm the build is published.
helm show chart oci://ghcr.io/n8n-io/n8n-helm-chart/n8n --version 2.0.0-preview.workerpools.1 | head -5
```

Increase `build` for a later attempt. The workflow does not overwrite a published version. Then set, in `terraform.tfvars`:

```hcl
n8n_chart_version = "2.0.0-preview.workerpools.1"
n8n_image_tag     = "3.4.1"
```

### From your own registry

Without write access to n8n-io/n8n-hosting, package the branch yourself and push it to a registry you control. The node group can pull from ECR in the same account without extra configuration.

```bash
AWS_REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
CHART_VERSION="2.0.0-preview.workerpools.1" # must be 2.x with a "preview." prerelease tag

# 1. Check out the branch.
git clone https://github.com/n8n-io/n8n-hosting.git /tmp/n8n-hosting
cd /tmp/n8n-hosting
git checkout preview/worker-pools

# 2. Render it. Expect one Deployment and one ScaledObject per pool, and a
#    ConfigMap named n8n-worker. No ConfigMap means the branch is still on the
#    chart 1.x layout, and the module's values will not work with it.
helm lint charts/n8n -f charts/n8n/ci/workerGroups-values.yaml
helm template n8n charts/n8n -f charts/n8n/ci/workerGroups-values.yaml \
  | grep -E '^kind: (Deployment|ScaledObject)$' | sort | uniq -c
helm template n8n charts/n8n -f charts/n8n/ci/workerGroups-values.yaml \
  | grep -A5 '^kind: ConfigMap$' | grep -B5 'name: n8n-worker'

# 3. Package it.
helm package charts/n8n --version "$CHART_VERSION" --destination /tmp/chart-pkg

# 4. Push it to ECR. The repository must be named n8n-helm-chart/n8n.
aws ecr create-repository --repository-name n8n-helm-chart/n8n --region "$AWS_REGION" >/dev/null 2>&1 || true
aws ecr get-login-password --region "$AWS_REGION" | helm registry login --username AWS --password-stdin "$REGISTRY"
helm push "/tmp/chart-pkg/n8n-$CHART_VERSION.tgz" "oci://$REGISTRY/n8n-helm-chart"

# 5. Confirm the chart is there.
helm show chart "oci://$REGISTRY/n8n-helm-chart/n8n" --version "$CHART_VERSION" | head -5
```

Then set, in `terraform.tfvars`:

```hcl
n8n_chart_version    = "2.0.0-preview.workerpools.1"
n8n_chart_repository = "oci://123456789012.dkr.ecr.us-east-1.amazonaws.com/n8n-helm-chart"
n8n_image_tag        = "3.4.1"
```

The ECR login lasts 12 hours. If a later `terraform apply` fails with `unauthorized` on the chart pull, run the login line from step 4 again.

To publish the chart under a numbered version, drop the prerelease suffix everywhere and add `n8n_worker_pools_chart_verified = true`.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id, n8n_license_key,
# n8n_chart_version and n8n_image_tag. Set n8n_chart_repository only if the
# chart is not in the default registry.

terraform init
terraform plan
terraform apply
```

The plan fails if the chart version does not pass the check above, or if `n8n_image_tag` is below 3.0.

## After apply

Follow [After apply](../small/README.md#after-apply) in `small`, then verify the pools.

### Verify the pools

Run the check script. It compares the pool Deployments and ScaledObjects in the cluster with this example's outputs, and fails if a pool is missing, mislabelled or not ready.

```bash
../../tests/scripts/verify-worker-pools.sh
```

To check by hand:

```bash
eval "$(terraform output -raw kubectl_config_command)"

# One Deployment and one ScaledObject per pool.
kubectl -n n8n get deploy,scaledobject -l app.kubernetes.io/component=worker-group

# The pool name reached the pods.
kubectl -n n8n get pods -l n8n.io/worker-pool=heavy \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[?(@.name=="n8n-worker")].env[?(@.name=="N8N_WORKER_POOL_NAME")].value}{"\n"}{end}'
```

The pools also appear in n8n under **Settings > Workers**.

If the pool pods crash-loop, check the license:

```bash
kubectl -n n8n logs -l n8n.io/worker-pool=<pool> -c n8n-worker --previous | grep licensed
```

`worker pools are not licensed` means the key lacks `feat:workerPools`. If the entitlement was added to a key that n8n had already activated, n8n keeps using the cached license. Delete the `license.cert` row from the `settings` table and restart the n8n Deployments.

### An end-to-end execution on a pool

The script checks that the pools exist. This checks that executions reach them. Assigning a project to a pool is done in n8n, not in Terraform.

1. In n8n, open a project, go to **Settings > Worker Pools**, and assign it to `heavy`.
2. In that project, create a workflow with a Manual Trigger and a Wait node of about 20 seconds. Run it.
3. While it runs, check that a `heavy` pod has the execution and the default workers do not:

   ```bash
   kubectl -n n8n logs -l n8n.io/worker-pool=heavy -c n8n-worker --since=2m | grep -i 'execution'

   kubectl -n n8n logs -l app.kubernetes.io/component=worker -c n8n-worker --since=2m | grep -i 'execution' || echo "default workers idle, as expected"
   ```

4. Unassign the project, run the workflow again, and check that it runs on a default worker.

### Assign a project to a pool that scales to zero

n8n only offers pools that have a running worker. `itop` starts at zero, so it is not offered until you start a worker once. The assignment is saved and survives the pool scaling back down.

```bash
kubectl -n n8n patch scaledobject n8n-worker-itop --type merge -p '{"spec":{"minReplicaCount":1}}'
# Assign the project in n8n, then:
kubectl -n n8n patch scaledobject n8n-worker-itop --type merge -p '{"spec":{"minReplicaCount":0}}'
```

Alternatively, set `min_replicas = 1` in `main.tf` for the first apply and lower it afterwards.

After that, a job for `itop` waits on its queue, KEDA starts a worker within about 15 seconds, and the pool returns to zero when the queue is empty.

### Check a pool's autoscaler

A pool that cannot reach Redis does not crash. It stays at its minimum and its queue never drains.

```bash
# READY must be True. A scaler that cannot reach Redis shows False.
kubectl -n n8n get scaledobject

# Queue depth as KEDA sees it.
kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/n8n/s0-redis-bull-jobs-heavy-wait?labelSelector=scaledobject.keda.sh/name=n8n-worker-heavy"

# The reason, when a scaler is not ready.
kubectl -n keda logs -l app=keda-operator
```

Do not use `kubectl get hpa` for this. Its TARGETS column shows `<unknown>` for a KEDA worker whether the scaler is healthy or not.

## Teardown

```bash
terraform destroy
```

## Production considerations

Do not run this example in production while worker pools are alpha. Otherwise, the same as [`small`](../small/README.md#production-considerations). This example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
