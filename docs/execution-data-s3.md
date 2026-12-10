# Execution data in S3

The module always stores n8n's binary data in S3. You can also move execution
data out of PostgreSQL and into the same bucket. Execution data is usually the
largest write load on the database, so this is the main way to take pressure
off RDS. On a small database it is often cheaper than resizing the instance.

## Requirements

- An Enterprise license with the `feat:executionDataS3` entitlement. This is a
  different entitlement from `feat:binaryDataS3`, so check it before you
  switch:

  ```bash
  kubectl -n n8n exec deploy/n8n-main -c n8n-main -- n8n license:info | grep -o 'feat:executionDataS3":[a-z]*'
  ```

  Without the entitlement, n8n refuses to start in `s3` mode. Every pod fails
  and the apply fails. Terraform cannot check entitlements at plan time.
- n8n 2.27 or later. The default chart ships n8n 3.x.

## Enable it

```hcl
module "n8n" {
  # ...

  n8n_execution_data_storage_mode = "s3" # default: "database"
}
```

The module sets the mode on main, worker and webhook processor pods. It reuses
the bucket, IAM policy and Pod Identity role that binary data already uses.

## What changes

- **Only new executions go to S3.** Existing executions stay in PostgreSQL and
  stay readable. If you switch back to `database`, executions already in S3
  stay readable while the bucket stays configured.
- **The executions list still reads from PostgreSQL.** Status and timings stay
  in the database. Only the execution payload moves.
- **n8n still prunes.** `n8n_pruning_max_age` and `n8n_pruning_max_count`
  delete the S3 object together with the database record.

## Durability trade-off

Execution data in S3 has no backup unless you add one.

| | `database` | `s3` |
| --- | --- | --- |
| Backups | RDS automated backups, kept for `db_backup_retention_period` (default 7 days) | None. The module does not enable versioning or replication. |
| Point-in-time recovery | Yes, within the retention window | No |
| Survives `terraform destroy` | Only if you set `db_skip_final_snapshot = false` or take a snapshot first | No, while `s3_force_destroy = true` (the default) |

If execution history matters to you, protect the bucket yourself. Its name is
the `s3_bucket_name` output. Enable versioning, add a replication rule, or
take periodic copies. With versioning on:

- `terraform destroy` has to delete every object version to remove the bucket.
- Any lifecycle rule needs `noncurrent_version_expiration`, or old versions
  accumulate.

## Lifecycle rules on the bucket

The module creates no lifecycle rule. Binary data and execution data need
opposite treatment:

| Data | Object key | Who deletes it |
| --- | --- | --- |
| Binary data | `workflows/{workflowId}/executions/{executionId}/binary_data/{fileId}` | Nobody. n8n leaves these objects in the bucket when it deletes an execution, so they accumulate until a lifecycle rule removes them. |
| Execution data | `workflows/{workflowId}/executions/{executionId}/execution_data/bundle.json` | n8n, when it prunes the execution. A lifecycle rule can delete objects that n8n still needs. |

A lifecycle rule cannot target binary data alone. S3 filters match a literal
key prefix, both key layouts share the same prefix, and n8n does not tag the
objects.

With `n8n_execution_data_storage_mode = "database"`, add a bucket-wide
expiration rule for binary data.

With `"s3"`, choose one:

- **No lifecycle rule.** Execution data is safe. Binary data grows without
  limit, so budget for it or run your own job that deletes only `binary_data/`
  keys.
- **An expiration well beyond n8n's own retention** (`n8n_pruning_max_age`,
  default 336 hours). n8n then deletes an execution before S3 reaches it. This
  is not a guarantee: a stalled prune leaves executions in place for longer.
  Do not use this option with `n8n_pruning_enabled = false`. n8n then never
  deletes execution data, and the rule removes data that executions still
  reference.
