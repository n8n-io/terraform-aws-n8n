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

## Reference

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
| <a name="input_n8n_execution_data_storage_mode"></a> [n8n\_execution\_data\_storage\_mode](#input\_n8n\_execution\_data\_storage\_mode) | Where n8n stores the data of each new execution. Passed to the module's n8n\_execution\_data\_storage\_mode. "database" keeps execution data in PostgreSQL; "s3" offloads it to the S3 bucket the module already creates for binary data. This example runs a db.t3.medium on the module's default 50 GB of gp2 (a 150 IOPS baseline), which leaves little room to absorb execution-data growth, so reaching for this is often cheaper than resizing the database. Requires n8n >= 2.27 (pin n8n\_image\_tag accordingly) and an Enterprise license carrying the feat:executionDataS3 entitlement, which is not the same one binary data offload uses. There is no backfill: existing executions stay readable where they were written. Read docs/execution-data-s3.md before enabling it, in particular the durability trade-off and the S3 lifecycle constraint. | `string` | `"database"` | no |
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
| <a name="input_n8n_worker_pools_chart_verified"></a> [n8n\_worker\_pools\_chart\_verified](#input\_n8n\_worker\_pools\_chart\_verified) | Passed to the module's n8n\_worker\_pools\_chart\_verified. Leave false for the documented path, a chart prerelease build whose tag starts with "preview." such as 2.0.0-preview.workerpools.1, which the module accepts from the version string alone. An upstream release candidate matching "-rc.<N>" (such as 2.0.0-rc.1), or a "-beta.N"/"-alpha.N" build, does NOT qualify for that automatic exemption: none of those is the tag the preview/worker-pools branch itself publishes, and main carries no queueMode.workerGroups at all regardless of its prerelease tag. Set true only when n8n\_chart\_version is a numbered build of the feature branch (or any other non-"preview." tagged build) served from a registry you control (see README.md, "Get a chart that renders pools") and you have confirmed it renders queueMode.workerGroups on the chart 2.0 env model; the module takes that at your word and never re-checks it. | `bool` | `false` | no |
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
