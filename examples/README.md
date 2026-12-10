# Examples

Each example is a complete Terraform configuration that you can copy and apply. All of them create their own VPC.

Start with [`small`](./small/README.md). The other examples are `small` with one thing changed, or a larger size.

| Example | What it shows |
| --- | --- |
| [`small`](./small/README.md) | The module's defaults, on Route 53. The starting point. |
| [`medium`](./medium/README.md) | Sizing for about 5 to 15 million executions a day. |
| [`large`](./large/README.md) | Sizing for about 50 to 60 million executions a day, with Aurora and PgBouncer. |
| [`cloudflare`](./cloudflare/README.md) | DNS and certificate validation in Cloudflare. |
| [`godaddy`](./godaddy/README.md) | DNS and certificate validation in GoDaddy. |
| [`split-ingress`](./split-ingress/README.md) | A public load balancer for webhooks and an internal one for the editor and API. |
| [`worker-pools`](./worker-pools/README.md) | Three named worker pools next to the default workers. Early alpha, not deployable yet. |
| [`customer-managed-redis`](./customer-managed-redis/README.md) | An existing Redis, with AUTH and TLS. |
| [`customer-managed-s3`](./customer-managed-s3/README.md) | An existing S3 bucket. |
| [`customer-managed-cluster`](./customer-managed-cluster/README.md) | An existing EKS cluster. |
| [`customer-managed-everything`](./customer-managed-everything/README.md) | An existing cluster, database, Redis, bucket and cluster controllers. |
| [`infrastructure-only`](./infrastructure-only/README.md) | Terraform creates the AWS infrastructure. A cluster operator installs n8n. |

## Choose a size

The `medium` and `large` sizes come from load testing. Use them as a starting point and adjust for your own workflows.

| | [`small`](./small/README.md) | [`medium`](./medium/README.md) | [`large`](./large/README.md) |
| --- | --- | --- | --- |
| Target scale | Development or a small team | 5 to 15 million executions a day | 50 to 60 million executions a day |
| Nodes | `t3.xlarge`, 3 to 6 | `m6i.2xlarge`, 5 to 15 | `m7i.4xlarge`, 10 to 50 |
| Database | RDS `db.t3.small` | RDS `db.m6g.2xlarge` | Aurora PostgreSQL I/O-Optimized, with PgBouncer |
| Redis | `cache.t3.medium` | `cache.r6g.large` | `cache.r6g.2xlarge` |
| Webhook pods | 2 to 4 | 5 to 50 | 30 to 80 |
| Worker pods | 1 to 10 | 5 to 40 | 20 to 320 |
| Measured ceiling | ~70 executions/s | ~475 to 490 executions/s | ~900 to 1,000 executions/s |
| Estimated cost per month | ~$440 | ~$2,200 | ~$17,700 at 10 nodes |

Costs are on-demand prices in `us-east-1`. The ceilings were measured with light synthetic workflows. Heavier workflows sustain less.

Every size runs Redis as a single node by default. To add a replica and automatic failover, see [docs/redis.md](../docs/redis.md).
