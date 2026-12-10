# Redis TLS and AUTH

By default, Redis accepts plaintext, unauthenticated connections from inside
the VPC. Its security group admits VPC traffic only. Queue payloads, which
include workflow execution data, cross the VPC unencrypted.

Set `redis_transit_encryption_enabled = true` to require TLS and a password.

## Enable on a new deployment

```hcl
module "n8n" {
  # ...
  redis_transit_encryption_enabled = true
}
```

The module then:

- enables TLS on the ElastiCache endpoint
- generates an AUTH token and stores it in a Kubernetes Secret
- configures n8n and the worker autoscaler to use both

One apply does all of it. To read the token:

```bash
terraform output -raw redis_auth_token
```

Redis stays a single node and costs the same. TLS, high availability and a
customer-managed KMS key are independent settings:

| Input | Gives you |
| --- | --- |
| `redis_transit_encryption_enabled` | TLS and AUTH |
| `redis_high_availability_enabled` | A replica in a second Availability Zone, with automatic failover |
| `redis_kms_encryption_enabled` | Encryption at rest with a customer-managed KMS key |

Any one of them moves Redis from a single-node cache cluster to a replication
group, which is encrypted at rest. The default single node is not encrypted at
rest.

## Enable on an existing deployment

What happens depends on what the deployment runs today.

| Today | What enabling TLS does |
| --- | --- |
| Default single node | Replaces Redis. Queued and running executions are lost. Follow [Change the Redis topology](./redis.md#change-the-redis-topology). |
| Replication group without TLS | The plan looks fine, then the apply fails. Follow [Add TLS to an existing replication group](#add-tls-to-an-existing-replication-group). |

The deployment runs a replication group if `redis_high_availability_enabled`
or `redis_kms_encryption_enabled` is already `true`.

## Add high availability to an encrypted group

Setting `redis_high_availability_enabled = true` on a deployment that already
uses TLS does not replace Redis. It takes two applies, because the AWS
provider adds the replica first and turns on automatic failover afterwards.

1. Drain the queue. Set `redis_high_availability_enabled = true` and apply.
   Expect one in-place update that raises the node count from one to two.
2. Wait until the replication group is `available`. Plan and apply again to
   turn on automatic failover. With `redis_apply_immediately = false`, the
   default, AWS waits for the next maintenance window. Set
   `redis_apply_immediately = true` for this apply to turn it on now.
3. Wait until AWS reports automatic failover as `enabled`. Remove
   `redis_apply_immediately = true` if you set it. The next plan should be
   empty.

## Add TLS to an existing replication group

AWS does not allow a replication group to go from plaintext to TLS in one
step. With `redis_transit_encryption_enabled = true` alone, the apply fails:

```text
InvalidParameterCombination: Direct transition from transit-encryption-disabled
to transit-encryption-enabled is not allowed. Update the cluster to
transit-encryption-mode preferred prior to enabling transit encryption.
```

Use the three steps below. None of them interrupts service. Do all three:
Redis is not fully secured until the last one.

If a maintenance window is easier, you can
[replace the group](#replace-the-group-instead).

### Step 1: accept TLS and plaintext

```hcl
redis_transit_encryption_enabled = true
redis_transit_encryption_mode    = "preferred"
redis_apply_immediately          = true # AWS rejects the change without it
```

Apply. Allow about 20 minutes. Redis now accepts both TLS and plaintext, and
the same apply moves the n8n pods to TLS.

No AUTH token exists yet, because AWS does not accept one in `preferred` mode.

> [!WARNING]
> In `preferred` mode, anything in the VPC can reach Redis unencrypted and
> without a password. Terraform warns on every apply while you stay in this
> mode. Go on to step 2.

### Step 2: require TLS and add the token

```hcl
redis_transit_encryption_mode = "required"
redis_apply_immediately       = true
```

Apply. Allow about 10 minutes. Redis stops accepting plaintext a few minutes
in. Nothing uses plaintext by then, because step 1 moved the pods to TLS.

The endpoint hostname changes in this step. Terraform updates n8n to use the
new one in the same apply.

### Step 3: require the token

After step 2 the token exists, but Redis still accepts connections without
it:

```console
$ redis-cli -h master.<group>.<id>.<region>.cache.amazonaws.com --tls ping
PONG
```

Rotate the token once to close this:

```bash
terraform apply -replace='module.n8n.random_password.redis_auth_token[0]'
```

This takes seconds. Redis accepts both the old and the new token during the
rotation, so pods keep their connection while they roll. A connection without
a token is now refused:

```console
$ redis-cli -h master.<group>.<id>.<region>.cache.amazonaws.com --tls ping
NOAUTH Authentication required.
```

You can then remove `redis_apply_immediately = true`.

### Replace the group instead

To get to TLS and a required token in one apply, replace the group:

```bash
terraform apply -replace='module.n8n.aws_elasticache_replication_group.n8n[0]'
```

This destroys the group and creates an encrypted one. Every queued job is
lost. Drain the workers first, as in
[Change the Redis topology](./redis.md#change-the-redis-topology).

## Use TLS with a Redis you already run

With `create_elasticache = false`, the module has no Redis to configure.
`redis_transit_encryption_enabled` then tells the module what your endpoint
requires:

- Set it to `true` if the endpoint only accepts TLS. n8n and the worker
  autoscaler connect with TLS.
- Set `redis_auth_token` or `redis_auth_token_secret_ref` if the endpoint
  needs a password.
- Leave all three unset for a plaintext endpoint with no password.

The module does not check that your endpoint matches.

Leave `redis_transit_encryption_mode` at its default. It only applies to a
Redis the module creates, and Terraform warns if you change it here.

See [Use a Redis you already run](./redis.md#use-a-redis-you-already-run) and
[`examples/customer-managed-redis`](../examples/customer-managed-redis/).

## Check worker autoscaling

Worker autoscaling reads queue depth from Redis through KEDA. The module gives
KEDA the same TLS and AUTH settings as the workers, for the default workers
and for every worker pool. The token is not written into the `ScaledObject`:
KEDA reads it from the Secret the worker pods already use.

If KEDA cannot reach Redis, nothing crashes. The default workers and every
worker pool stop scaling and keep their current replica count.

Do not rely on `kubectl get hpa` here. The `TARGETS` column can show
`<unknown>` for the worker autoscalers while scaling works. Check these
instead:

```bash
# READY is True for a healthy scaler and False for one that cannot reach Redis.
kubectl -n n8n get scaledobject

# The KEDA operator logs the reason.
kubectl -n keda logs -l app=keda-operator | grep -i 'connection to redis'

# The queue-depth metric itself.
kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/n8n/\
s0-redis-bull-jobs-wait?labelSelector=scaledobject.keda.sh/name=n8n-worker"
```

If you install KEDA yourself (`install_keda = false`), it must be able to
read Secrets in the n8n namespace. The KEDA chart allows this by default. With
`KEDA_RESTRICT_SECRET_ACCESS=true`, or with
`permissions.operator.restrict.secret` or
`permissions.metricServer.restrict.secret` set to `true`, KEDA cannot read the
token and workers stop scaling.
