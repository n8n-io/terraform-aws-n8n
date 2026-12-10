# Redis

n8n uses Redis for the execution queue and, with more than one main, for
leader election. By default the module creates a single ElastiCache node
(`redis_node_type`, default `cache.t3.medium`) with no failover, no TLS and no
password, reachable only from inside the VPC.

This page covers high availability, the eviction policy, and using a Redis you
already run. For TLS and AUTH, see [Redis TLS and AUTH](./redis-tls.md).

## High availability

Set `redis_high_availability_enabled = true` to run a primary and a replica in
two Availability Zones with automatic failover.

```hcl
module "n8n" {
  # ...
  redis_high_availability_enabled = true
  n8n_redis_timeout_threshold     = 60000
}
```

What changes:

| | Single node (default) | High availability |
| --- | --- | --- |
| Queued executions after a node loss | Lost | Kept on the promoted replica |
| Time to a working queue | Until AWS builds a new node | About 20 seconds to promote the replica |
| Encryption at rest | No | Yes, with the AWS-managed key |
| Redis cost | One node | Two nodes of `redis_node_type`, so about double |

High availability protects the queue. It does not hide the failover from n8n:
see the next section.

**Turning this on for an existing deployment replaces Redis** unless the
deployment already uses TLS or a customer-managed KMS key. See
[Change the Redis topology](#change-the-redis-topology).

### Keep pods running through a failover

n8n exits when it cannot reach Redis for
`QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD`, which is 10 seconds by default. A
failover takes longer than that, so every main, worker and webhook pod
restarts. Kubernetes brings them back within about a minute and the queue is
intact.

To avoid the restart, set `n8n_redis_timeout_threshold = 60000`. During a
failover the ElastiCache primary endpoint can keep pointing at the old node
for close to 50 seconds, and n8n retries in steps of about 11 seconds, so
`30000` is not enough.

The trade-off: with a 60-second threshold, pods also wait 60 seconds before
they exit when Redis is really down. Restarting does not help in that case
either, so this is usually acceptable.

`60000` is a recommendation, not a guarantee. To confirm it for your account,
force a failover and watch the pod logs for `Recovered Redis connection`:

```bash
aws elasticache test-failover \
  --replication-group-id <cluster_name>-redis-rg \
  --node-group-id 0001
```

### Change the Redis topology

The module creates one of two ElastiCache resources:

- A single-node cache cluster named `<cluster_name>-redis`. This is the
  default.
- A replication group named `<cluster_name>-redis-rg`. Any of
  `redis_high_availability_enabled`, `redis_transit_encryption_enabled` or
  `redis_kms_encryption_enabled` selects it.

Turning on the first of those three inputs on an existing deployment destroys
the single node and creates the replication group. Turning the last one off
does the reverse. **Everything queued or running at that moment is lost.** Do
it in a maintenance window:

1. Stop new work reaching n8n. Pause schedule triggers, or remove the webhook
   paths from the load balancer.
2. Wait for the workers to drain. The Redis keys `bull:jobs:wait` and
   `bull:jobs:active` are both at zero when they have.
3. Run `terraform apply`. Expect one destroy and one create for Redis, and an
   in-place update of the n8n Helm release.
4. Resume traffic.

Turning on a second or third of the three inputs modifies the replication
group in place. Two of those changes need more than one apply:

- [Add high availability to an encrypted group](./redis-tls.md#add-high-availability-to-an-encrypted-group)
- [Add TLS to an existing replication group](./redis-tls.md#add-tls-to-an-existing-replication-group)

## Eviction policy

`redis_maxmemory_policy` sets the `maxmemory-policy` of the Redis the module
creates. The default is `noeviction`.

With `noeviction`, a full Redis evicts nothing and rejects writes with an
out-of-memory error. The failure is visible, but it still hurts:

- New executions cannot be queued.
- A running job can fail to renew its lock. n8n then marks that execution as
  failed. It is not retried.
- n8n's cache also lives in this Redis in queue mode, and cache writes fail
  too.
- Leader election between mains can be affected.

Size Redis for the queue and the cache together, and alert before the node is
full. Use the ElastiCache `DatabaseMemoryUsagePercentage` metric. After an
out-of-memory event, check the execution list for executions that failed
during it.

Other values:

- `volatile-lru` is the ElastiCache default. It evicts keys that have a TTL
  when memory runs out. Some queue keys have a TTL, such as job locks, so
  queue state can disappear without an error.
- Avoid `allkeys-lru`, `allkeys-lfu` and `allkeys-random`. They can evict any
  key, including job data.

A change to this input applies immediately, whatever
`redis_apply_immediately` is set to. To confirm the active policy, read
`maxmemory_policy` from `INFO memory` in a debug pod. ElastiCache does not
allow `CONFIG GET`.

The input has no effect with `create_elasticache = false`. Terraform warns if
you set it there.

## Use a Redis you already run

Set `create_elasticache = false` and give the module the endpoint. The module
then creates no ElastiCache resources, subnet group or security group. It
points n8n and the worker autoscaler at your endpoint.

```hcl
module "n8n" {
  # ...
  create_elasticache = false
  redis_host         = aws_elasticache_replication_group.shared.primary_endpoint_address
  redis_port         = 6379                        # the default
  redis_auth_token   = var.shared_redis_auth_token # omit if the endpoint has no password
}
```

Before you apply:

- **Allow the EKS nodes in.** The endpoint must accept connections from the
  node subnets on `redis_port`. The security group rules are yours to write.
- **Match the endpoint's authentication.** If it needs a password, set
  `redis_auth_token`, or `redis_auth_token_secret_ref` to use a Kubernetes
  Secret you manage. If it uses a named Redis ACL user, also set
  `redis_username`. The module does not rotate these credentials.
- **Match the endpoint's TLS.** Set `redis_transit_encryption_enabled = true`
  if it only accepts TLS. See
  [Redis TLS and AUTH](./redis-tls.md#use-tls-with-a-redis-you-already-run).
- **Check its `maxmemory-policy`.** The module does not set it on a Redis it
  does not create. Use `noeviction`. See [Eviction policy](#eviction-policy).
- **Use the primary endpoint** of a replication group, not a node address, so
  the name follows the primary after a failover.
- **Set `create_elasticache = false` as well as `redis_host`.**
  `create_elasticache` defaults to `true`. With `redis_host` alone, the module
  still creates its own Redis and n8n uses that one. Terraform warns about
  this, and about Redis sizing inputs such as `redis_node_type` set alongside
  `create_elasticache = false`, where they do nothing.

[`examples/customer-managed-redis`](../examples/customer-managed-redis/) is a
runnable configuration with AUTH and TLS.

### Share one Redis between deployments

Two n8n deployments on one Redis must not share keys. Without a prefix, both
use the same command channel and the same queue. One symptom is `webhook not
registered` errors after you activate a workflow on the other deployment.

Set `redis_key_prefix` to a different value in each deployment:

```hcl
module "n8n_tenant_a" {
  # ...
  create_elasticache = false
  redis_host         = aws_elasticache_replication_group.shared.primary_endpoint_address
  redis_key_prefix   = "tenant-a"
}
```

The input sets both `N8N_REDIS_KEY_PREFIX` and `QUEUE_BULL_PREFIX`, and the
worker autoscaler reads the matching queue. The default is `null`, which
keeps n8n's own prefixes.

Changing the prefix on a running deployment abandons whatever is queued under
the old one. Drain the queue first, as in
[Change the Redis topology](#change-the-redis-topology).

The prefix does not separate databases. Two deployments that share one
PostgreSQL instance share the same n8n data, because the database name is
fixed at `n8n_enterprise`.
