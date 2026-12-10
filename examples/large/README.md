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

1. Stop sending load and wait for the workers to finish. Then empty Redis with `redis-cli -h <redis-host> FLUSHALL` from a pod in the cluster. This deletes every key, including anything queued or running, so only do it on a test deployment. Leftover queue state causes worker errors after a restart.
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

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
