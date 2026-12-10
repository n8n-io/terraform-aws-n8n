# Customer-managed Redis example

The same deployment as [`small`](../small/README.md), except that n8n uses a Redis the module does not create (`create_elasticache = false`). Use it as a reference when your organization already runs Redis or ElastiCache and n8n should connect to it.

The example connects with an AUTH token and TLS. See [docs/redis.md](../../docs/redis.md) for the inputs.

## What it creates

- A stand-in for your existing Redis, in the "Customer-managed Redis (stand-in)" section of `main.tf`: a two-node ElastiCache replication group with automatic failover, TLS required, an AUTH token, and a parameter group that sets `maxmemory-policy = noeviction`.
- Everything `small` creates except Redis, with the module pointed at the stand-in.

## Prerequisites

The same as [`small`](../small/README.md#prerequisites).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

## Use your own Redis

1. Delete the "Customer-managed Redis (stand-in)" section from `main.tf`, and the `customer_managed_redis_auth_token` and `customer_managed_redis_node_type` variables.
2. In `module "n8n"`, set your Redis's details:

   ```hcl
   create_elasticache               = false
   redis_host                       = "your-redis.abc123.use1.cache.amazonaws.com"
   redis_port                       = 6379
   redis_auth_token                 = var.your_redis_auth_token # omit if Redis has no AUTH
   redis_transit_encryption_enabled = true                      # omit if Redis is plaintext
   ```

3. For a replication group, use the primary endpoint as `redis_host`, not a node address. The primary endpoint follows a failover.
4. Allow the EKS node subnets to reach Redis on `redis_port`. The module creates no security group rules for a Redis it does not manage.
5. Check your Redis's `maxmemory-policy`. The module does not set one on a Redis it does not manage. Use `noeviction`. ElastiCache's default parameter group uses `volatile-lru`, which can evict keys that have a TTL, such as job locks, under memory pressure.

Pass the AUTH token as a variable whose value is known at plan time. A token generated in the same apply, such as a `random_password`, fails the plan.

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`.

## Production considerations

The same as [`small`](../small/README.md#production-considerations). The module still creates RDS and S3 here, and this example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
