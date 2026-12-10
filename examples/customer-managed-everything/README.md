# Customer-managed everything example

Deploys n8n onto infrastructure the module does not create: the EKS cluster, the database, Redis, the S3 bucket, the cluster controllers and the Ingress. Use it as a reference when a platform team already runs all of these.

For one layer at a time, see [`customer-managed-cluster`](../customer-managed-cluster/README.md), [`customer-managed-redis`](../customer-managed-redis/README.md) and [`customer-managed-s3`](../customer-managed-s3/README.md). [docs/customer-managed-infrastructure.md](../../docs/customer-managed-infrastructure.md) describes the inputs.

## What it creates

Stand-ins for your existing infrastructure, in plain Terraform:

- An EKS cluster with a node group and the `eks-pod-identity-agent` add-on.
- An RDS PostgreSQL instance.
- An ElastiCache replication group with TLS, an AUTH token and `maxmemory-policy = noeviction`.
- An S3 bucket with a public-access block and SSE-S3 encryption.
- An Ingress and its Route 53 alias record, in `ingress.tf` and `dns.tf`.

A direct call to `modules/controllers`, which installs the AWS Load Balancer Controller, Cluster Autoscaler, metrics-server, KEDA and the EBS CSI driver. It stands in for your platform team's own controller installs.

The n8n module, with every layer turned off and pointed at the stand-ins:

| Layer | Toggle | Points at |
| --- | --- | --- |
| EKS cluster | `create_eks = false` | `aws_eks_cluster.customer_managed` |
| Database | `create_database = false` | `aws_db_instance.customer_managed` |
| Redis | `create_elasticache = false` | `aws_elasticache_replication_group.customer_managed` |
| S3 bucket | `create_s3_bucket = false` | `aws_s3_bucket.customer_managed` |
| Controllers | `install_lbc`, `install_cluster_autoscaler`, `install_metrics_server`, `install_keda` and `create_ebs_csi`, all `false` | `module.controllers` |
| Ingress | `create_ingress = false` | `kubernetes_ingress_v1.n8n` in `ingress.tf` |

The example owns the Ingress because the module rejects `install_lbc = false` together with `create_ingress = true`. The Ingress in `ingress.tf` routes the same way the module's would: webhook path prefixes to the webhook processors, everything else to the main pods.

Do not add `depends_on = [module.controllers]` to `module "n8n"`. It creates a dependency cycle, because the controllers module uses providers configured from the n8n module's outputs.

## Prerequisites

The same as [`small`](../small/README.md#prerequisites).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

## Use your own infrastructure

Replace the stand-ins one layer at a time. With each stand-in, also delete its `customer_managed_*` output in `outputs.tf` and its entry in any `depends_on`. `terraform validate` fails while a reference to a deleted stand-in remains.

- **Cluster.** Delete the "Customer-managed EKS cluster (stand-in)" section of `main.tf`, the `customer_managed_node_*` variables, and the `kubernetes_version` variable with its argument in `module "n8n"`. Then:
  - Replace every remaining `aws_eks_cluster.customer_managed` reference with your cluster: its name in `module "n8n"`, `module "controllers"` and `dns.tf`, and its name, endpoint and CA certificate in `providers.tf`. A `data "aws_eks_cluster"` block gives you all three.
  - Replace `vpc_id`, `vpc_cidr_block`, `private_subnets` and `public_subnets` with your cluster's VPC. The plan fails if the cluster is in a different VPC.
  - Set `create_eks = false` in `module "controllers"`, so it does not duplicate Pod Identity associations the cluster already has.
  - Check [what your cluster must provide](../customer-managed-cluster/README.md#what-your-cluster-must-provide).
- **Database.** Delete the "Customer-managed RDS PostgreSQL (stand-in)" section and the `customer_managed_db_*` variables. Set `db_host` and `db_password`.
- **Redis.** Delete the "Customer-managed Redis (stand-in)" section and the `customer_managed_redis_*` variables. Set `redis_host`, `redis_auth_token` and `redis_transit_encryption_enabled`. Check your Redis's `maxmemory-policy`, as described in [`customer-managed-redis`](../customer-managed-redis/README.md#use-your-own-redis).
- **S3.** Delete the "Customer-managed S3 bucket (stand-in)" section and `customer_managed_s3_force_destroy`. Set `existing_s3_bucket_name`.
- **Controllers.** If your own tooling installs the controllers, delete the `module "controllers"` call. The controllers still need their IAM roles and Pod Identity associations. Either keep the call for those, with only the `install_*` toggles you need, or create the bindings another way.
- **Ingress.** If you have your own Ingress or load balancer setup, delete `ingress.tf`, `dns.tf` and the `alb_hostname` output. Route to the Services named by the module's `n8n_service_name` and `n8n_webhook_service_name` outputs.

## AWS Partner Revenue Measurement tag

EKS does not copy a node group's tags to the instances and volumes it launches, so the stand-in's nodes do not carry `aws-apn-id`. The same is true of your own node group unless it has a launch template with `tag_specifications`. Adding a launch template to an existing node group replaces its nodes. See [docs/partner-attribution-tag.md](../../docs/partner-attribution-tag.md).

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`. The database password is yours here, so only the encryption key needs backing up:

```bash
terraform output -raw n8n_encryption_key
```

## Production considerations

The module creates no database or bucket here, so their deletion protection, backups and encryption are set on your own resources, not through module inputs. The stand-ins in `main.tf` are configured for easy teardown and are not a production baseline.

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
| <a name="provider_kubernetes"></a> [kubernetes](#provider\_kubernetes) | ~> 3.0 |

## Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_controllers"></a> [controllers](#module\_controllers) | ../../modules/controllers | n/a |
| <a name="module_n8n"></a> [n8n](#module\_n8n) | ../.. | n/a |
| <a name="module_vpc"></a> [vpc](#module\_vpc) | terraform-aws-modules/vpc/aws | ~> 5.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudwatch_log_group.customer_managed_cluster](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_db_instance.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_instance) | resource |
| [aws_db_subnet_group.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_subnet_group) | resource |
| [aws_eks_addon.customer_managed_pod_identity](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_addon) | resource |
| [aws_eks_cluster.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_cluster) | resource |
| [aws_eks_node_group.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_node_group) | resource |
| [aws_elasticache_parameter_group.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/elasticache_parameter_group) | resource |
| [aws_elasticache_replication_group.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/elasticache_replication_group) | resource |
| [aws_elasticache_subnet_group.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/elasticache_subnet_group) | resource |
| [aws_iam_role.customer_managed_cluster](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.customer_managed_nodes](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy_attachment.customer_managed_cluster_policy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.customer_managed_nodes_cni](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.customer_managed_nodes_ecr](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.customer_managed_nodes_worker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_route53_record.n8n](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_s3_bucket.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_public_access_block.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.customer_managed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_security_group.customer_managed_rds](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.customer_managed_redis](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [kubernetes_ingress_v1.n8n](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/ingress_v1) | resource |
| [aws_availability_zones.available](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/availability_zones) | data source |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/caller_identity) | data source |
| [aws_lb.n8n](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/lb) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_aws_partner_attribution_tag"></a> [aws\_partner\_attribution\_tag](#input\_aws\_partner\_attribution\_tag) | Value of the aws-apn-id tag added to every taggable AWS resource this example and the module create, so AWS Partner Revenue Measurement attributes their spend to n8n. Passed to the module's aws\_partner\_attribution\_tag and merged into this example's own tags, which is how the VPC, NAT gateway and any stand-in infrastructure get it. This input owns the tag: an aws-apn-id key in tags is ignored. Set to an empty string to remove the tag from resources Terraform manages and stop new load balancers and volumes receiving it; EBS volumes that already exist keep it. Keep the default and validation in sync with the module root's variables.tf. | `string` | `"pc:26au7o6cdeh7fqdt376h9m9xk"` | no |
| <a name="input_aws_region"></a> [aws\_region](#input\_aws\_region) | AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1). | `string` | `"us-east-1"` | no |
| <a name="input_cluster_name"></a> [cluster\_name](#input\_cluster\_name) | Name for the EKS cluster. Keep to 14 characters or fewer: the module derives an ElastiCache cluster ID of `<cluster_name>-redis`, and AWS caps ElastiCache IDs at 20 chars. | `string` | `"n8n-cluster"` | no |
| <a name="input_customer_managed_db_engine_version"></a> [customer\_managed\_db\_engine\_version](#input\_customer\_managed\_db\_engine\_version) | PostgreSQL engine version for the stand-in database this example creates. Matches the module's own db\_engine\_version default. | `string` | `"18.6"` | no |
| <a name="input_customer_managed_db_instance_class"></a> [customer\_managed\_db\_instance\_class](#input\_customer\_managed\_db\_instance\_class) | RDS instance class for the stand-in database this example creates. Matches the module's own db\_instance\_class default (db.t3.small); a real customer-managed database would be sized for its own workload. | `string` | `"db.t3.small"` | no |
| <a name="input_customer_managed_db_password"></a> [customer\_managed\_db\_password](#input\_customer\_managed\_db\_password) | Master password for the stand-in database this example creates. Deliberately a plain variable, not a generated random\_password: this value is wired both into the stand-in's own password argument and into the module's db\_password, and a fresh random\_password.result is unknown until apply, which this example's Redis stand-in already ran into once (see customer\_managed\_redis\_auth\_token below and examples/customer-managed-redis's README for the full explanation of why that breaks a plan). A real customer-managed database's password is already a known secret the caller holds, not something Terraform generates in the same apply. The default below is fine for a disposable demo stack; generate and manage your own for anything that outlives one terraform destroy. | `string` | `"customer-managed-demo-db-password-change-me-1234"` | no |
| <a name="input_customer_managed_node_desired"></a> [customer\_managed\_node\_desired](#input\_customer\_managed\_node\_desired) | Initial number of worker nodes in the stand-in node group. Matches examples/small's implicit sizing (the module's own node\_desired default). Only applies at creation: the node group's desired\_size ignores changes afterward so the Cluster Autoscaler this example installs directly (via module.controllers) can own it without fighting plans/applies. | `number` | `3` | no |
| <a name="input_customer_managed_node_instance_type"></a> [customer\_managed\_node\_instance\_type](#input\_customer\_managed\_node\_instance\_type) | EC2 instance type for the stand-in cluster's node group. Matches the module's own node\_instance\_type default (t3.xlarge), not a cheaper demo size: the module's own variable description warns that a full multi-main n8n workload (main x2, worker x2, webhook x2 pods at minimum replicas) needs at least this much headroom for HPA to have room to scale. | `string` | `"t3.xlarge"` | no |
| <a name="input_customer_managed_node_max"></a> [customer\_managed\_node\_max](#input\_customer\_managed\_node\_max) | Maximum number of worker nodes the Cluster Autoscaler can scale the stand-in node group to. Matches examples/small's implicit sizing (the module's own node\_max default). | `number` | `6` | no |
| <a name="input_customer_managed_node_min"></a> [customer\_managed\_node\_min](#input\_customer\_managed\_node\_min) | Minimum number of worker nodes in the stand-in node group. Matches examples/small's implicit sizing (the module's own node\_min default). | `number` | `3` | no |
| <a name="input_customer_managed_redis_auth_token"></a> [customer\_managed\_redis\_auth\_token](#input\_customer\_managed\_redis\_auth\_token) | AUTH token for the stand-in replication group this example creates. Deliberately a plain variable, not a generated random\_password: a real customer-managed Redis's AUTH token is already a known secret the caller holds, not something Terraform generates in the same apply. That distinction is load-bearing here, not stylistic: this value is wired both into the stand-in's own auth\_token argument and into the module's redis\_auth\_token, and the module gates a resource count on whether redis\_auth\_token is null. A count expression can never depend on a value unknown until apply, which a fresh random\_password.result always is on its first create; wiring one in here would break terraform apply for every user of this example, not just its tests. The default below is fine for a disposable demo stack; generate and manage your own token for anything that outlives one terraform destroy. Must satisfy ElastiCache's AUTH constraints: 16-128 printable characters, and the only permitted non-alphanumerics are ! & # $ ^ < > -. https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/auth.html | `string` | `"customer-managed-demo-auth-token-change-me-1234"` | no |
| <a name="input_customer_managed_redis_node_type"></a> [customer\_managed\_redis\_node\_type](#input\_customer\_managed\_redis\_node\_type) | ElastiCache node type for the stand-in replication group this example creates. cache.t3.micro is the cheapest node type that supports encryption in transit; a real customer-managed Redis would be sized for its own workload, not this example's. | `string` | `"cache.t3.micro"` | no |
| <a name="input_customer_managed_s3_force_destroy"></a> [customer\_managed\_s3\_force\_destroy](#input\_customer\_managed\_s3\_force\_destroy) | Whether the stand-in bucket this example creates can be destroyed while it still holds objects. true here only so `terraform destroy` doesn't fail on a demo bucket; a real customer-managed bucket's lifecycle, including whether it can be force-destroyed, is that bucket owner's decision, not this module's or this example's. | `bool` | `true` | no |
| <a name="input_kubernetes_version"></a> [kubernetes\_version](#input\_kubernetes\_version) | Kubernetes version for the stand-in cluster this example creates, and the value passed to the module's own kubernetes\_version input (which the module uses only to warn if it does not match the existing cluster's actual version on the create\_eks = false path). Matches the module's own default so the two agree with no extra configuration. | `string` | `"1.35"` | no |
| <a name="input_n8n_additional_domains"></a> [n8n\_additional\_domains](#input\_n8n\_additional\_domains) | Extra hostnames n8n should answer on, beyond n8n\_domain. Each is added to the module-issued ACM certificate as a subject alternative name. Leave empty for a single hostname: this example's own ingress.tf routes one hostname only, so an entry here would be issued a certificate name with no Ingress rule serving it. | `list(string)` | `[]` | no |
| <a name="input_n8n_custom_extensions_path"></a> [n8n\_custom\_extensions\_path](#input\_n8n\_custom\_extensions\_path) | Absolute path inside the n8n container that n8n scans for custom nodes at startup (e.g. "/opt/n8n-nodes"). Maps to N8N\_CUSTOM\_EXTENSIONS, and is set on main, worker and webhook processor pods alike. Set this alongside n8n\_image\_repository when the custom image bakes community packages in: since n8n 1.0 the loader no longer reads the image's global node\_modules, so a plain npm install into the image is never scanned and the packages ship but never load. Nodes found here register under the package name CUSTOM, so a node installed from npm as n8n-nodes-example.myNode becomes CUSTOM.myNode and existing workflows referencing the npm-qualified type will not resolve. Leave null (the default) to omit the env var. | `string` | `null` | no |
| <a name="input_n8n_domain"></a> [n8n\_domain](#input\_n8n\_domain) | Fully-qualified domain name for n8n (e.g. n8n.example.com). The parent zone must be hosted in Route53 (pass its ID via route53\_zone\_id). | `string` | n/a | yes |
| <a name="input_n8n_execution_data_storage_mode"></a> [n8n\_execution\_data\_storage\_mode](#input\_n8n\_execution\_data\_storage\_mode) | Where n8n stores the data of each new execution. Passed to the module's n8n\_execution\_data\_storage\_mode. "database" keeps execution data in PostgreSQL; "s3" offloads it to the S3 bucket the module already creates for binary data. Requires n8n >= 2.27 (pin n8n\_image\_tag accordingly) and an Enterprise license carrying the feat:executionDataS3 entitlement, which is not the same one binary data offload uses. There is no backfill: existing executions stay readable where they were written. | `string` | `"database"` | no |
| <a name="input_n8n_extra_ca_pem"></a> [n8n\_extra\_ca\_pem](#input\_n8n\_extra\_ca\_pem) | Passed to the module's n8n\_extra\_ca\_pem: PEM CA certificate(s) trusted by the main, worker and webhook-processor pods for outbound TLS, for a TLS-inspecting egress proxy or a private CA; task-runner sidecars are not covered. Certificates only, never a private key. Leave null (the default) to add none. See [TLS proxy guide](../../docs/tls-proxy.md). | `string` | `null` | no |
| <a name="input_n8n_extra_env"></a> [n8n\_extra\_env](#input\_n8n\_extra\_env) | Passed to the module's n8n\_extra\_env: extra environment variables for the n8n containers on every role (main, worker, webhook processor), not the task runner sidecars, e.g. HTTP\_PROXY, HTTPS\_PROXY and NO\_PROXY for an egress proxy. The module rejects names it manages. Values are stored in plaintext in Terraform state and the Helm release, so never embed credentials in a proxy URL (http://user:pass@proxy). See [TLS proxy guide](../../docs/tls-proxy.md). | <pre>list(object({<br/>    name  = string<br/>    value = string<br/>  }))</pre> | `[]` | no |
| <a name="input_n8n_image_pull_secrets"></a> [n8n\_image\_pull\_secrets](#input\_n8n\_image\_pull\_secrets) | Names of existing Kubernetes secrets of type kubernetes.io/dockerconfigjson, in the n8n namespace, that the pods authenticate to their image registry with. Leave empty (the default) unless n8n\_image\_repository points somewhere the node group's IAM role cannot already reach: a public registry and an ECR repository in this account both pull without credentials. Setting it hands ownership of the n8n ServiceAccount from the Helm chart to the module, which is how the module delivers the secrets to the pods, rather than through the chart's own top-level imagePullSecrets value, which the module leaves unset. Create and rotate the secrets yourself; the module takes names, not credentials, so none of them land in Terraform state. Cross-account ECR is the exception and should not use this: its authorization tokens expire after 12 hours, so add the node group role to the source repository's policy instead. | `list(string)` | `[]` | no |
| <a name="input_n8n_image_repository"></a> [n8n\_image\_repository](#input\_n8n\_image\_repository) | Container image repository for the n8n application, without a tag (e.g. "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n"). Leave null to use the Helm chart's own repository (docker.n8n.io/n8nio/n8n). Set this to run a custom image, for example one with community packages baked in so they are not reinstalled on every pod boot. The image must be pullable by the node group's IAM role (ECR in the same account is) or be public, otherwise name a dockerconfigjson secret in n8n\_image\_pull\_secrets, and n8n\_task\_runner\_image\_tag usually has to be set alongside it. | `string` | `null` | no |
| <a name="input_n8n_image_tag"></a> [n8n\_image\_tag](#input\_n8n\_image\_tag) | n8n application image tag to deploy (e.g. "3.4.1"). Leave null to use the selected Helm chart's default (appVersion 3.4.1 (n8n 3.x) in chart 2.0.0). Chart 2.x needs n8n 3.x: the module rejects a tag below 3.0 at plan, so an install on n8n 2.x moves to n8n 3.x rather than pinning its current version. That move is one-way: n8n 3.0 changes the database on first start, so a rollback needs a database restore. Within n8n 3.x, pin the running version before a chart upgrade to avoid a downgrade. See the [upgrade guide](../../docs/upgrading-n8n.md#moving-from-chart-1160-to-200). | `string` | `null` | no |
| <a name="input_n8n_license_key"></a> [n8n\_license\_key](#input\_n8n\_license\_key) | n8n license activation key. Requires Enterprise with feat:multipleMainInstances by default; Business is supported with n8n\_main\_hpa\_min\_replicas = 1. Get one at https://n8n.io/pricing | `string` | n/a | yes |
| <a name="input_n8n_main_hpa_min_replicas"></a> [n8n\_main\_hpa\_min\_replicas](#input\_n8n\_main\_hpa\_min\_replicas) | Minimum (and therefore default) replica count for n8n main pods, passed straight through to the module's own n8n\_main\_hpa\_min\_replicas. Leave null (the default) to use the module's default of 2 (multi-main, needs an Enterprise/Startup license carrying feat:multipleMainInstances). Set to 1 to run a single main pod in plain queue mode instead, which only needs a Business-tier license: n8n's multi-main leader-election gate never engages at 1 replica. | `number` | `null` | no |
| <a name="input_n8n_proxy_hops"></a> [n8n\_proxy\_hops](#input\_n8n\_proxy\_hops) | Passed to the module's n8n\_proxy\_hops: number of proxies in front of n8n that add an X-Forwarded-For entry (this example's own ALB, create\_ingress = false, counts as 1; an additional proxy or WAF that adds its own entry makes 2). At any hop count of 1 or more, a caller that bypasses the declared proxy chain can forge X-Forwarded-For and spoof its client IP, including an in-cluster caller that reaches the n8n Services directly. When a proxy sits in front of the ALB, restrict the ALB to that proxy's egress addresses with an inbound-cidrs annotation on the Ingress in ingress.tf, and keep in-cluster callers off the n8n Services. Leave null (the default) to use the module's default of 1. See [TLS proxy guide](../../docs/tls-proxy.md). | `number` | `null` | no |
| <a name="input_n8n_task_runner_image_repository"></a> [n8n\_task\_runner\_image\_repository](#input\_n8n\_task\_runner\_image\_repository) | Container image repository for the task runner sidecar (n8nio/runners), without a tag or digest (e.g. "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-runners"). Leave null to use the Helm chart's own repository (n8nio/runners). Set alongside n8n\_image\_repository when mirroring both images into the same private registry; the two are independent. Use n8n\_task\_runner\_image\_tag for the runner tag. Private-registry pull access is granted the same way as n8n\_image\_repository, through n8n\_image\_pull\_secrets on the module-managed ServiceAccount. | `string` | `null` | no |
| <a name="input_n8n_task_runner_image_tag"></a> [n8n\_task\_runner\_image\_tag](#input\_n8n\_task\_runner\_image\_tag) | Image tag for the task runner sidecar (`n8nio/runners`). Leave null to inherit the n8n application image's tag, which is correct as long as that tag is a published n8n version. Set it to the underlying n8n version when running a custom image whose tag is not one (e.g. n8n\_image\_tag = "3.4.1-mypackages" together with n8n\_task\_runner\_image\_tag = "3.4.1"); otherwise the sidecar image cannot be pulled and every pod carrying a runner stays in ImagePullBackOff (workers only in upstream chart 2.0.0 queue mode). | `string` | `null` | no |
| <a name="input_route53_zone_id"></a> [route53\_zone\_id](#input\_route53\_zone\_id) | Route53 hosted zone ID for the parent of n8n\_domain (e.g. the zone for example.com if n8n\_domain = n8n.example.com). The module creates the ACM certificate and validation records inside this zone; this example's own dns.tf creates the alias A-record, since create\_ingress = false means the module owns no load balancer to point one at. | `string` | n/a | yes |
| <a name="input_tags"></a> [tags](#input\_tags) | Additional AWS tags to apply to every resource this example creates. | `map(string)` | `{}` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_alb_hostname"></a> [alb\_hostname](#output\_alb\_hostname) | Hostname of the ALB this example's own Ingress provisions, via the directly-invoked module.controllers' Load Balancer Controller. The alias A-record for n8n\_domain already points at it. |
| <a name="output_customer_managed_cluster_name"></a> [customer\_managed\_cluster\_name](#output\_customer\_managed\_cluster\_name) | Name of the stand-in EKS cluster this example creates, playing the part of a platform team's already-existing cluster. This is the value that fills module.n8n's existing\_eks\_cluster\_name in this example. |
| <a name="output_customer_managed_rds_endpoint"></a> [customer\_managed\_rds\_endpoint](#output\_customer\_managed\_rds\_endpoint) | Address of the stand-in RDS instance this example creates, playing the part of a customer's already-existing database. This is the value that fills module.n8n's db\_host in this example. |
| <a name="output_customer_managed_redis_endpoint"></a> [customer\_managed\_redis\_endpoint](#output\_customer\_managed\_redis\_endpoint) | Primary endpoint of the stand-in replication group this example creates, playing the part of a customer's existing Redis. This is the value that fills module.n8n's redis\_host in this example. |
| <a name="output_customer_managed_s3_bucket_name"></a> [customer\_managed\_s3\_bucket\_name](#output\_customer\_managed\_s3\_bucket\_name) | Name of the stand-in bucket this example creates, playing the part of a customer's existing S3 bucket. This is the value that fills module.n8n's existing\_s3\_bucket\_name in this example. |
| <a name="output_db_password"></a> [db\_password](#output\_db\_password) | RDS PostgreSQL password in effect. Echoes customer\_managed\_db\_password back in this example, since create\_database = false. |
| <a name="output_kubectl_config_command"></a> [kubectl\_config\_command](#output\_kubectl\_config\_command) | Command to configure kubectl for this cluster. |
| <a name="output_n8n_encryption_key"></a> [n8n\_encryption\_key](#output\_n8n\_encryption\_key) | n8n encryption key. Back this up in a password manager. |
| <a name="output_n8n_url"></a> [n8n\_url](#output\_n8n\_url) | URL to access n8n once the ALB finishes provisioning (~5 min after apply). |
| <a name="output_namespace"></a> [namespace](#output\_namespace) | Kubernetes namespace n8n is deployed into. |
<!-- END_TF_DOCS -->
