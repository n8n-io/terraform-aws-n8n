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
  - Set `create_eks = false` in `module "controllers"`. If the cluster already runs the Load Balancer Controller or Cluster Autoscaler, also set `install_lbc` or `install_cluster_autoscaler` to `false`, or the module creates a second IAM role and Pod Identity association for it.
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

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
