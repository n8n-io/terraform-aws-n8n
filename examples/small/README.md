# Small example

The starting point for a new deployment. It creates a VPC and deploys n8n into it with the module's defaults. DNS and the certificate use Route 53.

See the [examples index](../README.md) for how `small` compares with `medium` and `large`.

## What it creates

- A VPC with public and private subnets in two availability zones and one NAT gateway.
- Everything the module creates: the ACM certificate, the DNS alias record for `n8n_domain`, EKS, RDS PostgreSQL, ElastiCache Redis, the S3 bucket, the cluster controllers and the n8n Helm release.

## Prerequisites

- An n8n license key. The default multi-main setup needs an Enterprise license. See [docs/license.md](../../docs/license.md).
- A Route 53 hosted zone for the parent domain (`example.com` for `n8n.example.com`), and its zone ID.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

The load balancer takes about five minutes to become reachable after the apply finishes.

## After apply

Back up the encryption key and the database password. They cannot be re-issued, and without the encryption key the credentials stored in n8n are unreadable.

```bash
terraform output -raw n8n_encryption_key
terraform output -raw db_password
```

Then follow [docs/post-deployment.md](../../docs/post-deployment.md).

## Teardown

```bash
terraform destroy
```

If the destroy fails or leaves resources behind, see [docs/destroy-cleanup.md](../../docs/destroy-cleanup.md).

## Production considerations

The defaults let `terraform destroy` remove everything, including data. Change these in `terraform.tfvars` before you run production workloads:

| Input | Default | Production |
| --- | --- | --- |
| `db_deletion_protection` | `false` | `true` |
| `db_skip_final_snapshot` | `true` | `false`, and set `db_final_snapshot_identifier` |
| `db_delete_automated_backups` | `true` | `false` |
| `db_backup_retention_period` | `7` | Match your recovery point objective (up to 35 days) |
| `s3_force_destroy` | `true` | `false` |

Some settings cannot change after the first apply. Read [docs/build-time-decisions.md](../../docs/build-time-decisions.md) first.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
