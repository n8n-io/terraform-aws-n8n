# Low-cost evaluation setup

[`examples/small`](../examples/small/) is the cheapest runnable example, but it still runs two main pods, two webhook processors, a worker and three `t3.xlarge` nodes. To evaluate the module for less, run a single main on one node with a small database.

Do not use this setup in production. It has no redundancy.

## Inputs to set

| Input | Value | Effect |
|---|---|---|
| `n8n_main_hpa_min_replicas` | `1` | One main pod. A Business license is enough. |
| `n8n_webhook_hpa_min_replicas`, `n8n_webhook_hpa_max_replicas` | `1` | One webhook processor. |
| `n8n_worker_keda_min_replicas`, `n8n_worker_keda_max_replicas` | `1` | One worker. |
| `node_min`, `node_desired` | `1` | One node. `node_desired` must sit between `node_min` and `node_max`. |
| `node_max` | `2` | Room to replace a node. |
| `db_instance_class` | `db.t4g.micro` | The cheapest RDS class. It allows few connections; see below. |
| `db_multi_az` | `false` | No standby instance. This roughly halves the database cost. |
| `db_postgresdb_pool_size` | `3` or lower | Keeps n8n within the database's connection limit. |

```hcl
module "n8n" {
  # ...
  n8n_main_hpa_min_replicas    = 1
  n8n_webhook_hpa_min_replicas = 1
  n8n_webhook_hpa_max_replicas = 1
  n8n_worker_keda_min_replicas = 1
  n8n_worker_keda_max_replicas = 1

  node_min     = 1
  node_desired = 1
  node_max     = 2

  db_instance_class       = "db.t4g.micro"
  db_multi_az             = false
  db_postgresdb_pool_size = 3
}
```

`examples/small` passes through only `n8n_main_hpa_min_replicas` from this list. Call the module from your own root module, or add the other inputs to a copy of the example.

Redis and S3 need no change.

## PostgreSQL connection budget

Each main, worker and webhook processor pod can open up to `db_postgresdb_pool_size` connections. The most n8n can open is:

```text
db_postgresdb_pool_size x (max main + max worker + max webhook replicas + worker pool maximums)
```

With `n8n_worker_keda_pause = true`, count `n8n_worker_keda_paused_replica_count` as the worker maximum if it is higher.

Keep that below the instance's `max_connections`, with headroom for the extra pods a rolling update starts. RDS derives `max_connections` from the instance class's memory. To read the live value, run `SHOW max_connections` on the instance.

| Setup | Connections n8n can open | `max_connections` |
|---|---|---|
| This page: 3 pods, pool size 3, `db.t4g.micro` | 9 | About 112 by AWS's formula; expect less |
| Module defaults: 6 + 10 + 4 pods, pool size 9, `db.t3.small` | 180 | 191, of which n8n can use 184 |

The module defaults fit with only 4 connections to spare, and anything else that connects to the database, such as `psql` or a monitoring agent, uses the same 184. If you raise a replica maximum or the pool size, raise `db_instance_class` too.

`terraform plan` warns when the configured maximums exceed the known limit of the instance class. The warning does not fail the plan. It stays silent for instance classes it has no limit for and with `create_database = false`, so no warning is not proof that the setup fits.
