# Customer-managed infrastructure

By default the module creates everything except the VPC. You can instead point
it at infrastructure you already run, one layer at a time.

Each layer has a `create_<x>` or `install_<x>` input that defaults to `true`.
Set it to `false` and supply the reference inputs for that layer. The plan
fails if a required reference is missing, and warns if you supply a reference
the module is not using.

## Layers

| Layer | Toggle | Reference inputs |
| --- | --- | --- |
| VPC and subnets | Always yours | `vpc_id`, `vpc_cidr_block`, `private_subnets`, `public_subnets` |
| ACM certificate | Set `certificate_arn` | `certificate_arn` |
| Route 53 records | Leave `route53_zone_id` unset | None. You create the DNS records. |
| EKS cluster and node group | `create_eks` | `existing_eks_cluster_name`, `existing_eks_cluster_prerequisites_confirmed` |
| RDS PostgreSQL | `create_database` | `db_host`, and `db_password` or `db_password_secret_ref` |
| ElastiCache Redis | `create_elasticache` | `redis_host`, `redis_port`, `redis_auth_token` or `redis_auth_token_secret_ref`, `redis_transit_encryption_enabled` |
| S3 bucket | `create_s3_bucket` | `existing_s3_bucket_name` |
| RDS KMS key | `create_db_kms_key` | `db_kms_key_arn`. Add `db_logs_kms_key_enabled` and `db_logs_kms_key_arn` to encrypt the PostgreSQL log group too. |
| S3 KMS key | `create_s3_kms_key` | `s3_kms_key_arn` |
| EBS CSI driver | `create_ebs_csi` | None. The cluster must already run one. |
| Load Balancer Controller, Cluster Autoscaler, metrics-server, KEDA | `install_lbc`, `install_cluster_autoscaler`, `install_metrics_server`, `install_keda` | None. The cluster must already run an equivalent. |
| Pod Identity Agent | Follows `create_eks` | None. With `create_eks = false` the cluster must already run the add-on. |
| Ingress | `create_ingress` | None. See [Ingress](./ingress.md). |
| Everything inside the cluster | `create_kubernetes_resources` | None. See [Infrastructure-only mode](./infrastructure-only.md). |

Each input's full description is in the [Inputs table](../README.md#inputs).

## Before you combine layers

- **Existing EKS cluster.** `existing_eks_cluster_prerequisites_confirmed =
  true` states that you have checked four things the module cannot: the
  cluster has schedulable node capacity, its node groups carry the Cluster
  Autoscaler auto-discovery tags, Terraform can reach the API server, and
  nothing on the cluster collides with the names the module installs. Read the
  input's description before you set it.
- **Controllers.** An `install_<x> = false` toggle skips the Helm install.
  When the module creates the cluster, it still creates the IAM role and Pod
  Identity association for the Load Balancer Controller and Cluster
  Autoscaler. n8n still needs what the controller provides: metrics-server for
  the main and webhook autoscalers, KEDA for the worker `ScaledObject`, and a
  load balancer controller for the Ingress.
- **Existing cluster with its own Load Balancer Controller.** The module
  rejects `install_lbc = false` together with `create_ingress = true`. Set
  `create_ingress = false` and bring your own Ingress, pointed at the
  controller you already run. See [Ingress](./ingress.md). Setting
  `install_lbc = true` instead installs a second controller on the cluster.
  Do that only when the existing controller serves a different
  `IngressClass`.
- **KMS keys.** Set the `create_*_kms_key` toggle to `false` as well as
  passing the ARN. The ARN alone does not switch the module to your key. See
  [Database](./database.md) for the key policy the PostgreSQL log group
  needs.
- **Redis.** See [Redis](./redis.md) for AUTH, TLS and sharing one Redis
  between two deployments.
- **Settings fixed at creation.** Some choices cannot change in place later.
  See [Settings that can't change after the first apply](./build-time-decisions.md).
- **A database host holds one n8n deployment.** The database name is fixed at
  `n8n_enterprise`, so two deployments with the same `db_host` share the same
  tables. To move n8n to a new stack and keep its database, stop the old
  deployment first, then point the new one at the host.

## Connect workers that run outside the cluster

The module does not create or scale a worker fleet outside EKS, such as an ECS
service. It exposes what such a fleet needs to join the same queue and
storage as outputs: `redis_endpoint`, `redis_auth_token`, `rds_endpoint`,
`db_password`, `s3_bucket_name` and `n8n_encryption_key`. The `db_password`
output is `null` when `db_password_write_only = true`. The `n8n_encryption_key`
output is `null` when you set `n8n_encryption_key_secret_ref` or
`create_kubernetes_resources = false`.

## Examples

Each example builds a stand-in for infrastructure you would already have and
points the module at it.

| Example | Customer-managed layer |
| --- | --- |
| [`customer-managed-redis`](../examples/customer-managed-redis/) | Redis with AUTH and TLS |
| [`customer-managed-s3`](../examples/customer-managed-s3/) | S3 bucket |
| [`customer-managed-cluster`](../examples/customer-managed-cluster/) | EKS cluster and node group |
| [`customer-managed-everything`](../examples/customer-managed-everything/) | Cluster, database, Redis, S3 and every controller |

## Not supported

- **Adopting resources with `terraform import`.** Bring existing
  infrastructure under Terraform in your own configuration, then reference it
  with the inputs above.
- **Checking the security settings of what you bring.** The module does not
  read back your bucket's encryption or your Redis's TLS configuration. It
  only checks your inputs against each other. Securing a resource you manage
  is yours. See [Shared responsibility](./shared-responsibility.md).

Adding a new customer-managed layer to the module? See
[Contributing: customer-managed layers](./contributing-customer-managed-layers.md).
