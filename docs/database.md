# Database

The module creates an RDS for PostgreSQL instance by default
(`create_database = true`). This page covers its encryption key, its master
password, and the settings that protect its data from deletion.

To use a database you already run, see
[Customer-managed infrastructure](./customer-managed-infrastructure.md). To
verify the server certificate on the connection from n8n, see
[PostgreSQL TLS certificate verification](./postgresql-tls.md).

## Bring your own KMS key

By default the module creates a KMS key and uses it for the instance's
storage, Performance Insights data, and the `postgresql` log group. To use a
key you already own, set both inputs:

```hcl
create_db_kms_key = false
db_kms_key_arn    = "arn:aws:kms:eu-west-1:123456789012:key/1a2b3c4d-..."
```

- `db_kms_key_arn` on its own is ignored. The plan warns you.
- The identity that runs Terraform needs `kms:DescribeKey` and
  `kms:CreateGrant` on the key.
- The plan fails if the key is missing, disabled, pending deletion,
  asymmetric, sign-only, or in another region.
- Decide this before the first apply. RDS cannot change the storage key of
  an existing instance.

The S3 bucket follows the same pattern with `create_s3_kms_key` and
`s3_kms_key_arn`.

### Encrypt the log group with your key

With your own key, the `postgresql` log group uses the CloudWatch Logs
AWS-managed key until you opt in. The plan reports this each time. To put the
log group on your key:

1. Add this statement to the key policy. CloudWatch Logs rejects a key
   without it.

   ```json
   {
     "Sid": "AllowCloudWatchLogsEncrypt",
     "Effect": "Allow",
     "Principal": { "Service": "logs.<region>.amazonaws.com" },
     "Action": [
       "kms:Encrypt",
       "kms:Decrypt",
       "kms:ReEncrypt*",
       "kms:GenerateDataKey*",
       "kms:DescribeKey"
     ],
     "Resource": "*",
     "Condition": {
       "ArnLike": {
         "kms:EncryptionContext:aws:logs:arn": "arn:aws:logs:<region>:<account-id>:log-group:/aws/rds/instance/n8n-postgres-<cluster_name>/postgresql"
       }
     }
   }
   ```

   The condition limits the statement to this one log group.

2. Set both inputs:

   ```hcl
   db_logs_kms_key_enabled = true
   db_logs_kms_key_arn     = "arn:aws:kms:eu-west-1:123456789012:key/1a2b3c4d-..."
   ```

`db_logs_kms_key_arn` can be the same key as `db_kms_key_arn` or a different
one. The ARN without the toggle changes nothing. The toggle fails the plan
while `create_db_kms_key = true`, because the module's own key already
carries the statement.

## Write-only master password

By default the module generates the RDS master password and keeps it in
Terraform state. `db_password_write_only = true` sends a password you supply
to RDS without writing it to state. You provide:

- `db_password_wo`: the password, from an ephemeral source.
- `db_password_secret_ref`: a Kubernetes Secret you manage, in the n8n
  namespace, that holds the same password. n8n reads the password from it.

With this mode on, the `db_password` output is `null`. Back up the password
from your own source.

Setting it from the first apply of a new deployment needs nothing more. On an
existing instance, follow the migration below.

### Migrate an existing instance

Do not turn the toggle on and change the password in one apply. An
[open AWS provider issue](https://github.com/hashicorp/terraform-provider-aws/issues/42582)
can leave the instance with a password that matches neither value, and that
apply also removes the old password from state. Migrate with the current
password first, then rotate.

1. Read the current password while `db_password_write_only` is still `false`:

   ```bash
   terraform output -raw db_password
   ```

2. Create a Kubernetes Secret in the n8n namespace (`namespace`, default
   `n8n`) that holds that password under its key (default `password`). Do not
   reuse `n8n-enterprise-db-secret`. The next step deletes it.
3. Set `db_password_write_only = true`, `db_password_wo` to the same current
   password, and `db_password_secret_ref` to the new Secret. Run
   `terraform apply`. The plan destroys the generated password and the
   module's database Secret, and updates the instance in place. It does not
   replace the instance.
4. Confirm n8n reconnects to the database.
5. Rotate the password, because the old one is still readable in earlier
   state versions. See [Rotate the password](#rotate-the-password).

### Rotate the password

Rotate in a maintenance window. New database connections fail between the
apply and the restart.

1. Put the new password in your Secret.
2. Set `db_password_wo` to the new password, increment
   `db_password_wo_version`, and run `terraform apply`. Do this straight
   after step 1. A pod that restarts in between reads a password RDS does not
   accept yet.
3. Restart n8n. Neither step above restarts the pods, and they read the
   password only at startup.

   ```bash
   kubectl -n <namespace> rollout restart \
     deployment/n8n-main deployment/n8n-worker deployment/n8n-webhook-processor
   ```

   Include any `n8n-worker-<pool>` Deployments from `n8n_worker_pools`.
4. Confirm n8n reconnects.

If n8n cannot connect, set the instance password to the value in the Secret,
then restart the Deployments again. This reads the password from the Secret
into a temporary file only you can read, so it stays out of your shell
history:

```bash
(
  set -euo pipefail
  umask 077
  REQ=$(mktemp)
  trap 'rm -f "$REQ"' EXIT
  kubectl -n <namespace> get secret <secret-name> -o json \
    | jq -e --arg key '<key>' --arg id 'n8n-postgres-<cluster_name>' '
        (.data[$key] // "" | @base64d) as $pw
        | if ($pw | length) == 0 then error("Secret key missing or empty")
          else {DBInstanceIdentifier: $id, MasterUserPassword: $pw} end' > "$REQ"
  aws rds modify-db-instance --cli-input-json "file://$REQ"
)
```

Leave out `--apply-immediately`. RDS applies a password change straight away
without it, and the flag would also apply every other pending modification.

### Switch back to the generated password

Setting `db_password_write_only = false` on a live instance rotates the
password. Remove `db_password_wo` and `db_password_secret_ref` in the same
change. The apply then:

- generates a new password and stores it in Terraform state
- changes the instance's master password in place
- recreates the module's database Secret and rolls n8n onto it

Expect a short window of failed connections while RDS applies the change. Do
this in a maintenance window and confirm n8n reconnects. Your own Secret is
no longer used and holds a password the database rejects, so delete it.

## Restore from a snapshot

Set `db_snapshot_identifier` to create the database from an RDS snapshot
instead of empty. Use it when you rebuild a stack and want to keep its data.

```hcl
module "n8n" {
  # ...
  db_snapshot_identifier = "n8n-before-rebuild"
  n8n_encryption_key     = var.original_n8n_encryption_key
}
```

- **Use it on a new stack only.** Setting it on a deployment that already has
  a database destroys that database and restores the snapshot in its place.
- **Supply the original encryption key.** Without the `n8n_encryption_key` the
  snapshot was taken with, n8n cannot read the credentials in it.
- **Match the snapshot's encryption.** An encrypted snapshot needs
  `db_storage_encrypted = true` and `db_kms_key_arn` set to the snapshot's
  key. An unencrypted one needs `db_storage_encrypted = false`. To change the
  key, copy the snapshot to the new key first.
- **Use a snapshot of a module-managed instance.** The database in it must be
  named `n8n_enterprise`.
- For a snapshot shared from another account, pass its ARN.

After the restore, the master password is the one the module generates, not
the one the snapshot was taken with.

## Protect data from deletion

The defaults let `terraform destroy` remove everything, which suits
evaluation. Change them for production:

| Input | Default | Production |
| --- | --- | --- |
| `db_deletion_protection` | `false` | `true` |
| `db_skip_final_snapshot` | `true` | `false`, and set `db_final_snapshot_identifier` |
| `db_delete_automated_backups` | `true` | `false` |
| `s3_force_destroy` | `true` | `false` |
| `db_backup_retention_period` | `7` | Match your recovery point objective, up to 35 days |

All of these change in place on a live deployment. None replaces the instance
or the bucket.

- **Apply before you destroy.** These settings take effect from Terraform
  state, not from your configuration files. If you change one and run
  `terraform destroy` without `terraform apply` first, the old value is used.
  A final snapshot you configured but never applied is not taken.
- **Automated backups do not outlive the instance** unless
  `db_delete_automated_backups = false`. `db_backup_retention_period` only
  sets how long they are kept while the instance exists.
- **The final snapshot identifier must be unique** in the account and region.
  A duplicate makes the destroy fail.
- **Deletion protection blocks `terraform destroy`** until you set it back to
  `false` and apply. With `s3_force_destroy = false`, destroy fails with
  `BucketNotEmpty` until you empty the bucket.

[Destroy and cleanup](./destroy-cleanup.md#when-deletion-protection-or-data-retention-is-enabled)
describes what a destroy does when these protections are on.

### Keep the encryption keys

A retained snapshot or bucket is only recoverable if its KMS key still
exists. With the defaults, the module creates the keys for RDS and S3, and
`terraform destroy` schedules them for deletion after 7 days. A key that is
pending deletion cannot decrypt anything.

For data you need to recover after a destroy, use keys you manage outside the
module:

```hcl
create_db_kms_key = false
db_kms_key_arn    = "arn:aws:kms:<region>:<account-id>:key/<key-id>"

create_s3_kms_key = false
s3_kms_key_arn    = "arn:aws:kms:<region>:<account-id>:key/<key-id>"
```

Decide this before the first apply. On an existing deployment, RDS cannot
change the storage key in place, and a new bucket key applies only to objects
written afterwards. The
[key survival checklist](./destroy-cleanup.md#key-survival-checklist) covers
that case.

Also save the `n8n_encryption_key` output outside Terraform state. A restored
database without it keeps its workflows but cannot decrypt stored
credentials.
