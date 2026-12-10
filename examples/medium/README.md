# Medium example

A production deployment sized for about 5 to 15 million executions a day (60 to 175 requests per second on average). It has the same shape as [`small`](../small/README.md): it creates its own VPC and uses Route 53.

```text
Route 53 ─► ALB ─► EKS (5 to 15 × m6i.2xlarge)
                    ├─ n8n main pods          (3 to 24)
                    ├─ n8n webhook processors (5 to 50)
                    └─ n8n workers            (5 to 40, scaled by KEDA)
                         ├─ RDS PostgreSQL db.m6g.2xlarge (Multi-AZ)
                         └─ ElastiCache Redis cache.r6g.large
```

## Sizing

| Resource | Value | Why |
| --- | --- | --- |
| Nodes | `m6i.2xlarge`, 5 to 15 | Five warm nodes (40 vCPU) absorb traffic spikes without waiting for new nodes |
| Database | `db.m6g.2xlarge`, Multi-AZ | Enough memory to keep the execution tables cached |
| Database storage | 200 GiB gp3, autoscaling to 400 GiB | 3,000 baseline IOPS |
| Redis | `cache.r6g.large` | About four times the memory of `small` |
| Main pods | 3 to 24 | Mains serve the editor and API only. Three keep the editor up through a node drain |
| Webhook pods | 5 to 50 | |
| Worker pods | 5 to 40 | Scaled on queue depth |
| Worker concurrency | 10 | The best setting for fast or CPU-bound workflows. See below |
| Pruning | 7 days or 500,000 executions | |
| Webhook memory limit | 2 Gi | 1 Gi is tight under sustained load |

In load tests this configuration sustained about 475 to 490 executions per second. Database CPU was the first limit.

n8n deletes pruned executions at a fixed 100 per second. If you complete executions faster than that for long periods, the execution tables grow whatever the retention settings say.

### Worker concurrency

Each worker has a 1 vCPU limit and is CPU-bound at a concurrency of 10 for fast workflows. Raising the value does not add throughput and makes tail latency worse. It also hides the backlog from new workers, because jobs a worker has already claimed cannot move to a worker that KEDA adds later.

Raise `n8n_worker_concurrency` only if your workflows spend most of their time waiting on slow upstream calls. In tests with a 2-second upstream call, 50 more than doubled throughput. Watch worker CPU and memory when you change it.

## Estimated cost

On-demand prices in `us-east-1`:

| Resource | Per month |
| --- | --- |
| EKS nodes (5 × `m6i.2xlarge`) | ~$1,402 |
| RDS `db.m6g.2xlarge` (Multi-AZ) | ~$560 |
| ElastiCache `cache.r6g.large` | ~$121 |
| EKS control plane | ~$73 |
| NAT gateway | ~$35 |
| **Total** | **~$2,200** |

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

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`.

To use `kubectl` against the cluster:

```bash
$(terraform output -raw kubectl_config_command)
```

## Production considerations

The same as [`small`](../small/README.md#production-considerations). This example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
