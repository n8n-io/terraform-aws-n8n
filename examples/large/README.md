# Large example

A production deployment sized for about 50 to 60 million executions a day (580 to 700 requests per second on average). It differs from [`small`](../small/README.md) in more than size: it runs Aurora PostgreSQL behind PgBouncer in place of the module's RDS instance, uses larger subnets, and tunes the VPC CNI.

> **n8n does not officially support Aurora.** n8n does not test or certify Aurora PostgreSQL, and problems that only occur on Aurora are outside official support. If that matters to you, use the module's RDS instance (`create_database = true`) sized for your load.

```text
Route 53 ─► ALB ─► EKS (10 to 50 × m7i.4xlarge)
                    ├─ n8n main pods          (6 to 60)
                    ├─ n8n webhook processors (30 to 80)
                    └─ n8n workers            (20 to 320, scaled by KEDA)
                         ├─ PgBouncer (8 replicas, transaction mode)
                         │    └─ Aurora PostgreSQL (writer + reader)
                         └─ ElastiCache Redis cache.r6g.2xlarge
```

## Capacity

In load tests with a light synthetic workflow, this configuration sustained about 900 to 1,000 requests per second with an error rate under 0.1% and p95 latency under 2 seconds. Results near 1,000 were not repeatable, and the limit there is lock contention inside the Aurora writer. Treat 1,000 requests per second as an upper bound. Real workflows are heavier and sustain less.

## Sizing

| Resource | Value | Why |
| --- | --- | --- |
| Nodes | `m7i.4xlarge`, 10 to 50 | The load tests used 20 to 23 nodes. The maximum of 50 is headroom for heavier workflows |
| Node disk | 100 GiB | The 20 GiB EKS default fills up with images and execution data at this scale |
| Private subnets | 2 × /20 | /24 subnets run out of IP addresses at 20 or more large nodes |
| VPC CNI | `WARM_ENI_TARGET=0`, `WARM_IP_TARGET=2` | Stops each node reserving a full network interface of spare IPs |
| Database | Aurora PostgreSQL I/O-Optimized, 1 writer and 1 reader | No IOPS ceiling, and automatic failover |
| PgBouncer | 8 replicas, 1 vCPU each, transaction mode | PgBouncer is single-threaded, so add replicas, not CPU |
| Database pool per pod | `db_postgresdb_pool_size = 20` | A smaller pool backs up under bursts, and n8n then reports the database as down and returns 503s. The load tests also set `db_ping_timeout_ms = 20000`, which this example does not set |
| Redis | `cache.r6g.2xlarge` | Headroom. Redis is not the limit at this tier |
| Main pods | 6 to 60 | Mains serve the editor and API only |
| Webhook pods | 30 to 80 | |
| Worker pods | 20 to 320 | Throughput at this tier scales with the number of workers |
| Worker concurrency | 10 | Workers are CPU-bound at 1 vCPU. Higher values add no throughput, and newly scaled workers can't pick up the backlog |
| Pruning | 24 hours or 5 million executions | See the note below |
| Webhook memory | 1 Gi request, 4 Gi limit | 2 Gi caused out-of-memory errors under load |

n8n deletes pruned executions at a fixed 100 per second, about 8.6 million a day. This tier completes executions faster than that, so plan for the execution tables to grow.

## Estimated cost

On-demand prices in `us-east-1`:

| Resource | Per month |
| --- | --- |
| EKS nodes (10 × `m7i.4xlarge`) | ~$5,887 |
| EKS nodes at the maximum (50 × `m7i.4xlarge`) | ~$29,434 |
| Aurora writer `db.r6g.8xlarge` | ~$5,606 |
| Aurora reader `db.r6g.8xlarge` | ~$5,606 |
| ElastiCache `cache.r6g.2xlarge` | ~$480 |
| EKS control plane | ~$73 |
| NAT gateways (2) | ~$70 |
| **Total at 10 nodes** | **~$17,700** |
| **Total at 50 nodes** | **~$41,300** |

One-year reserved instances cut the compute cost by about 35%.

## Prerequisites

The same as [`small`](../small/README.md#prerequisites).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

The apply takes about 30 minutes. Most of that is Aurora.

## After apply

Follow [After apply](../small/README.md#after-apply) in `small`.

To use `kubectl` against the cluster:

```bash
$(terraform output -raw kubectl_config_command)
```

## Troubleshooting

If pods keep logging `Database is not ready!` after a configuration change:

1. Restart PgBouncer to drop stale Aurora connections: `kubectl rollout restart deployment/pgbouncer -n <namespace>`.
2. If that does not help, scale every n8n Deployment to 0, wait until Aurora shows fewer than 10 connections, and scale back up.

Before a load test, start from a clean state:

1. Empty Redis with `redis-cli -h <redis-host> FLUSHALL` from a pod in the cluster. This deletes everything queued. Leftover queue state causes worker errors after a restart.
2. Restart the n8n and PgBouncer Deployments.
3. Wait for Aurora's connection count to settle.

## Teardown

```bash
terraform destroy
```

The Aurora cluster's KMS key stays in `PendingDeletion` for 7 days after the destroy. You can apply again with the same `cluster_name` straight away, because each apply creates a new key alias.

## Production considerations

The defaults let `terraform destroy` remove everything, including data. Change these before you run production workloads:

| Where | Setting | Default | Production |
| --- | --- | --- | --- |
| `aurora.tf` | `deletion_protection` on `aws_rds_cluster.n8n` | `false` | `true` |
| `aurora.tf` | `skip_final_snapshot` on `aws_rds_cluster.n8n` | `true` | `false`, and set `final_snapshot_identifier` |
| `terraform.tfvars` | `s3_force_destroy` | `true` | `false` |

The module's `db_deletion_protection`, `db_skip_final_snapshot`, `db_final_snapshot_identifier` and `db_delete_automated_backups` inputs have no effect here, because the module does not manage the database. Set the equivalent arguments in `aurora.tf`. When you turn on `deletion_protection`, also remove the `checkov:skip=CKV_AWS_139` comment on the cluster.

Some settings cannot change after the first apply. Read [docs/build-time-decisions.md](../../docs/build-time-decisions.md) first. Its RDS rows do not apply to this example.

## Reference

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.13 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | ~> 6.0 |
| <a name="requirement_helm"></a> [helm](#requirement\_helm) | ~> 3.0 |
| <a name="requirement_kubernetes"></a> [kubernetes](#requirement\_kubernetes) | ~> 3.0 |
| <a name="requirement_random"></a> [random](#requirement\_random) | ~> 3.0 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_aws"></a> [aws](#provider\_aws) | ~> 6.0 |
| <a name="provider_kubernetes"></a> [kubernetes](#provider\_kubernetes) | ~> 3.0 |
| <a name="provider_random"></a> [random](#provider\_random) | ~> 3.0 |

## Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_n8n"></a> [n8n](#module\_n8n) | ../.. | n/a |
| <a name="module_vpc"></a> [vpc](#module\_vpc) | terraform-aws-modules/vpc/aws | ~> 5.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudwatch_log_group.aurora_postgresql](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_db_parameter_group.aurora](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_parameter_group) | resource |
| [aws_db_subnet_group.aurora](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_subnet_group) | resource |
| [aws_eks_addon.vpc_cni](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_addon) | resource |
| [aws_iam_role.rds_enhanced_monitoring](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy_attachment.rds_enhanced_monitoring](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_kms_alias.aurora](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_alias) | resource |
| [aws_kms_key.aurora](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key) | resource |
| [aws_rds_cluster.n8n](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rds_cluster) | resource |
| [aws_rds_cluster_instance.reader](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rds_cluster_instance) | resource |
| [aws_rds_cluster_instance.writer](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rds_cluster_instance) | resource |
| [aws_rds_cluster_parameter_group.aurora](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rds_cluster_parameter_group) | resource |
| [aws_security_group.aurora](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [kubernetes_deployment.pgbouncer](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/deployment) | resource |
| [kubernetes_namespace.pgbouncer](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/namespace) | resource |
| [kubernetes_pod_disruption_budget_v1.pgbouncer](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/pod_disruption_budget_v1) | resource |
| [kubernetes_secret.pgbouncer](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/secret) | resource |
| [kubernetes_service.pgbouncer](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/service) | resource |
| [random_password.aurora](https://registry.terraform.io/providers/hashicorp/random/latest/docs/resources/password) | resource |
| [aws_availability_zones.available](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/availability_zones) | data source |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/caller_identity) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_aurora_instance_class"></a> [aurora\_instance\_class](#input\_aurora\_instance\_class) | Aurora PostgreSQL instance class for both the writer and reader. db.r6g.8xlarge (32 vCPU, 256 GB) is validated for this example's target throughput of ~50–60+M executions/day. Scale down for lower throughput targets or Reserved Instance pricing. | `string` | `"db.r6g.8xlarge"` | no |
| <a name="input_aurora_query_logging_enabled"></a> [aurora\_query\_logging\_enabled](#input\_aurora\_query\_logging\_enabled) | Create and attach Aurora PostgreSQL 18 parameter groups that enforce rds.force\_ssl and log DDL plus queries slower than 1 second. Defaults to false so upgrading an existing example deployment retained on Aurora 16 by lifecycle.ignore\_changes does not try to attach incompatible Aurora 18 parameter groups. Enable only for a new deployment or after confirming the live cluster runs the configured 18.4 major. | `bool` | `false` | no |
| <a name="input_aws_partner_attribution_tag"></a> [aws\_partner\_attribution\_tag](#input\_aws\_partner\_attribution\_tag) | Value of the aws-apn-id tag added to every taggable AWS resource this example and the module create, so AWS Partner Revenue Measurement attributes their spend to n8n. Passed to the module's aws\_partner\_attribution\_tag and merged into this example's own tags, which is how the VPC, NAT gateway and any stand-in infrastructure get it. This input owns the tag: an aws-apn-id key in tags is ignored. Set to an empty string to remove the tag from resources Terraform manages and stop new load balancers and volumes receiving it; EBS volumes that already exist keep it. Keep the default and validation in sync with the module root's variables.tf. | `string` | `"pc:26au7o6cdeh7fqdt376h9m9xk"` | no |
| <a name="input_aws_region"></a> [aws\_region](#input\_aws\_region) | AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1). | `string` | `"us-east-1"` | no |
| <a name="input_certificate_arn"></a> [certificate\_arn](#input\_certificate\_arn) | ARN of a pre-validated ACM certificate covering n8n\_domain. Set this when you already manage your certificate lifecycle outside this example (for example a wildcard cert reused across multiple deployments). Set exactly one of route53\_zone\_id or certificate\_arn. | `string` | `null` | no |
| <a name="input_cluster_name"></a> [cluster\_name](#input\_cluster\_name) | Name for the EKS cluster. Keep to 14 characters or fewer — the module derives an ElastiCache cluster ID of `<cluster_name>-redis`, and AWS caps ElastiCache IDs at 20 chars. Use only lowercase letters, digits and hyphens: the name is also used for the EKS cluster, which does not accept periods, and in the S3 bucket name `n8n-<cluster_name>-<id>`, which does not accept uppercase letters or underscores. The module rejects uppercase letters and underscores at plan time. | `string` | `"n8n-large"` | no |
| <a name="input_n8n_custom_extensions_path"></a> [n8n\_custom\_extensions\_path](#input\_n8n\_custom\_extensions\_path) | Absolute path inside the n8n container that n8n scans for custom nodes at startup (e.g. "/opt/n8n-nodes"). Maps to N8N\_CUSTOM\_EXTENSIONS, and is set on main, worker and webhook processor pods alike. Set this alongside n8n\_image\_repository when the custom image bakes community packages in: since n8n 1.0 the loader no longer reads the image's global node\_modules, so a plain npm install into the image is never scanned and the packages ship but never load. Nodes found here register under the package name CUSTOM, so a node installed from npm as n8n-nodes-example.myNode becomes CUSTOM.myNode and existing workflows referencing the npm-qualified type will not resolve. Leave null (the default) to omit the env var. | `string` | `null` | no |
| <a name="input_n8n_domain"></a> [n8n\_domain](#input\_n8n\_domain) | Fully-qualified domain name for n8n (e.g. n8n.example.com). The parent zone must either be hosted in Route53 (pass its ID via route53\_zone\_id) or covered by a pre-validated ACM certificate (pass its ARN via certificate\_arn). | `string` | n/a | yes |
| <a name="input_n8n_execution_data_storage_mode"></a> [n8n\_execution\_data\_storage\_mode](#input\_n8n\_execution\_data\_storage\_mode) | Where n8n stores the data of each new execution. Passed to the module's n8n\_execution\_data\_storage\_mode. "database" keeps execution data in PostgreSQL; "s3" offloads it to the S3 bucket the module already creates for binary data, which is the main lever for relieving write pressure on the database at this tier's volume. Requires n8n >= 2.27 (pin n8n\_image\_tag accordingly) and an Enterprise license carrying the feat:executionDataS3 entitlement, which is not the same one binary data offload uses. There is no backfill: existing executions stay readable where they were written. Read docs/execution-data-s3.md before enabling it, in particular the durability trade-off and the S3 lifecycle constraint. | `string` | `"database"` | no |
| <a name="input_n8n_extra_ca_pem"></a> [n8n\_extra\_ca\_pem](#input\_n8n\_extra\_ca\_pem) | Passed to the module's n8n\_extra\_ca\_pem: PEM CA certificate(s) trusted by the main, worker and webhook-processor pods for outbound TLS, for a TLS-inspecting egress proxy or a private CA; task-runner sidecars are not covered. Certificates only, never a private key. Leave null (the default) to add none. See [TLS proxy guide](../../docs/tls-proxy.md). | `string` | `null` | no |
| <a name="input_n8n_extra_env"></a> [n8n\_extra\_env](#input\_n8n\_extra\_env) | Passed to the module's n8n\_extra\_env: extra environment variables for the n8n containers on every role (main, worker, webhook processor), not the task runner sidecars, e.g. HTTP\_PROXY, HTTPS\_PROXY and NO\_PROXY for an egress proxy. The module rejects names it manages. Values are stored in plaintext in Terraform state and the Helm release, so never embed credentials in a proxy URL (http://user:pass@proxy). See [TLS proxy guide](../../docs/tls-proxy.md). | <pre>list(object({<br/>    name  = string<br/>    value = string<br/>  }))</pre> | `[]` | no |
| <a name="input_n8n_image_pull_secrets"></a> [n8n\_image\_pull\_secrets](#input\_n8n\_image\_pull\_secrets) | Names of existing Kubernetes secrets of type kubernetes.io/dockerconfigjson, in the n8n namespace, that the pods authenticate to their image registry with. Leave empty (the default) unless n8n\_image\_repository points somewhere the node group's IAM role cannot already reach: a public registry and an ECR repository in this account both pull without credentials. Setting it hands ownership of the n8n ServiceAccount from the Helm chart to the module, which is how the module delivers the secrets to the pods, rather than through the chart's own top-level imagePullSecrets value, which the module leaves unset. Create and rotate the secrets yourself; the module takes names, not credentials, so none of them land in Terraform state. Cross-account ECR is the exception and should not use this: its authorization tokens expire after 12 hours, so add the node group role to the source repository's policy instead. | `list(string)` | `[]` | no |
| <a name="input_n8n_image_repository"></a> [n8n\_image\_repository](#input\_n8n\_image\_repository) | Container image repository for the n8n application, without a tag (e.g. "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n"). Leave null to use the Helm chart's own repository (docker.n8n.io/n8nio/n8n). Set this to run a custom image, for example one with community packages baked in so they are not reinstalled on every pod boot. The image must be pullable by the node group's IAM role (ECR in the same account is) or be public, otherwise name a dockerconfigjson secret in n8n\_image\_pull\_secrets, and n8n\_task\_runner\_image\_tag usually has to be set alongside it. | `string` | `null` | no |
| <a name="input_n8n_image_tag"></a> [n8n\_image\_tag](#input\_n8n\_image\_tag) | n8n application image tag to deploy (e.g. "3.4.1"). Leave null to use the selected Helm chart's default (appVersion 3.4.1 (n8n 3.x) in chart 2.0.0). Chart 2.x needs n8n 3.x: the module rejects a tag below 3.0 at plan, so an install on n8n 2.x moves to n8n 3.x rather than pinning its current version. That move is one-way: n8n 3.0 changes the database on first start, so a rollback needs a database restore. Within n8n 3.x, pin the running version before a chart upgrade to avoid a downgrade. See the [upgrade guide](../../docs/upgrading-n8n.md#moving-from-chart-1160-to-200). | `string` | `null` | no |
| <a name="input_n8n_license_key"></a> [n8n\_license\_key](#input\_n8n\_license\_key) | n8n license activation key. Requires Enterprise with feat:multipleMainInstances by default; Business is supported with n8n\_main\_hpa\_min\_replicas = 1. Get one at https://n8n.io/pricing | `string` | n/a | yes |
| <a name="input_n8n_main_hpa_min_replicas"></a> [n8n\_main\_hpa\_min\_replicas](#input\_n8n\_main\_hpa\_min\_replicas) | Minimum (and default) replica count for n8n main pods, passed straight through to the module's own n8n\_main\_hpa\_min\_replicas. Defaults to 6 here, not the module's own default of 2, to match this tier's editor/API concurrency floor (see the comment beside its use in main.tf): mains carry no webhooks or manual executions, so this ceiling tracks concurrent editor and REST API users rather than raw execution throughput. 6 replicas needs an Enterprise/Startup license carrying feat:multipleMainInstances. Set to 1 to run a single main pod in plain queue mode instead, which only needs a Business-tier license: n8n's multi-main leader-election gate never engages at 1 replica. | `number` | `6` | no |
| <a name="input_n8n_proxy_hops"></a> [n8n\_proxy\_hops](#input\_n8n\_proxy\_hops) | Passed to the module's n8n\_proxy\_hops: number of proxies in front of n8n that add an X-Forwarded-For entry (the module's own ALB counts as 1, an additional proxy or WAF that adds its own entry makes 2). At any hop count of 1 or more, a caller that bypasses the declared proxy chain can forge X-Forwarded-For and spoof its client IP, including an in-cluster caller that reaches the n8n Services directly. When a proxy sits in front of the ALB, restrict the ALB to that proxy's egress addresses with the module's alb\_inbound\_cidrs or alb\_inbound\_prefix\_list\_ids input, which this example does not pass through (add it in main.tf), and keep in-cluster callers off the n8n Services. Leave null (the default) to use the module's default of 1. See [TLS proxy guide](../../docs/tls-proxy.md). | `number` | `null` | no |
| <a name="input_n8n_task_runner_image_repository"></a> [n8n\_task\_runner\_image\_repository](#input\_n8n\_task\_runner\_image\_repository) | Container image repository for the task runner sidecar (n8nio/runners), without a tag or digest (e.g. "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-runners"). Leave null to use the Helm chart's own repository (n8nio/runners). Set alongside n8n\_image\_repository when mirroring both images into the same private registry; the two are independent. Use n8n\_task\_runner\_image\_tag for the runner tag. Private-registry pull access is granted the same way as n8n\_image\_repository, through n8n\_image\_pull\_secrets on the module-managed ServiceAccount. | `string` | `null` | no |
| <a name="input_n8n_task_runner_image_tag"></a> [n8n\_task\_runner\_image\_tag](#input\_n8n\_task\_runner\_image\_tag) | Image tag for the task runner sidecar (`n8nio/runners`). Leave null to inherit the n8n application image's tag, which is correct as long as that tag is a published n8n version. Set it to the underlying n8n version when running a custom image whose tag is not one (e.g. n8n\_image\_tag = "3.4.1-mypackages" together with n8n\_task\_runner\_image\_tag = "3.4.1"); otherwise the sidecar image cannot be pulled and every pod carrying a runner stays in ImagePullBackOff (workers only in upstream chart 2.0.0 queue mode). | `string` | `null` | no |
| <a name="input_route53_zone_id"></a> [route53\_zone\_id](#input\_route53\_zone\_id) | Route53 hosted zone ID for the parent of n8n\_domain. Set this when you want the example to issue the ACM certificate and create the alias record automatically. Set exactly one of route53\_zone\_id or certificate\_arn. | `string` | `null` | no |
| <a name="input_s3_force_destroy"></a> [s3\_force\_destroy](#input\_s3\_force\_destroy) | Passed to the module's s3\_force\_destroy. Leave null (the default) to use the module's teardown-friendly default of true. | `bool` | `null` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Additional AWS tags to apply to every resource this example creates. | `map(string)` | `{}` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_alb_hostname"></a> [alb\_hostname](#output\_alb\_hostname) | ALB hostname. The alias A-record for n8n\_domain is already created in Route53 — this output is informational. |
| <a name="output_aurora_reader_endpoint"></a> [aurora\_reader\_endpoint](#output\_aurora\_reader\_endpoint) | Aurora cluster reader endpoint — use this for read-only reporting queries. |
| <a name="output_aurora_writer_endpoint"></a> [aurora\_writer\_endpoint](#output\_aurora\_writer\_endpoint) | Aurora cluster writer endpoint — used by PgBouncer to connect to the primary instance. |
| <a name="output_db_password"></a> [db\_password](#output\_db\_password) | Aurora PostgreSQL password — back this up in a password manager. |
| <a name="output_kubectl_config_command"></a> [kubectl\_config\_command](#output\_kubectl\_config\_command) | Command to configure kubectl for this cluster. |
| <a name="output_n8n_encryption_key"></a> [n8n\_encryption\_key](#output\_n8n\_encryption\_key) | n8n encryption key — back this up in a password manager. |
| <a name="output_n8n_url"></a> [n8n\_url](#output\_n8n\_url) | URL to access n8n once the ALB finishes provisioning (~5 min after apply). |
| <a name="output_namespace"></a> [namespace](#output\_namespace) | Kubernetes namespace n8n is deployed into. |
<!-- END_TF_DOCS -->
