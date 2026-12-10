# Secrets

## Secrets the module generates

The module generates these values and stores them in Kubernetes Secrets in
the n8n namespace:

| Secret | Output | Not generated when |
| --- | --- | --- |
| n8n encryption key | `n8n_encryption_key` | You set `n8n_encryption_key` or `n8n_encryption_key_secret_ref` |
| RDS password | `db_password` | `create_database = false`, or `db_password_write_only = true` |
| Redis AUTH token | `redis_auth_token` | Redis AUTH is off (the default), or `create_elasticache = false`. See [Redis TLS and AUTH](./redis-tls.md). |
| Task runner token | none | Never. It is internal to the deployment. |

The outputs are sensitive and the values are held in Terraform state. Protect
the state accordingly.

**Back up the encryption key and the database password straight after the
first apply:**

```bash
terraform output -raw n8n_encryption_key
terraform output -raw db_password
```

The encryption key cannot be reissued. If you lose it, every credential stored
in n8n is unrecoverable.

Three cases where the output is `null` and the backup is yours to arrange:

- With `n8n_encryption_key_secret_ref`, the key exists only in your Secret.
- With `create_kubernetes_resources = false`, the module generates no
  encryption key and no task runner token. The cluster operator creates those
  Secrets and backs up the key from there. See
  [Infrastructure-only mode](./infrastructure-only.md).
- With `db_password_write_only = true`, back up the password from the source
  that supplies `db_password_wo`. See [Database](./database.md).

For the license, see [License](./license.md).

## Credential overwrites

n8n
[credential overwrites](https://docs.n8n.io/administer/manage-credentials/credential-overwrites/)
preconfigure shared credential fields and hide them from users. Put the JSON
in a Kubernetes Secret and reference it:

```hcl
resource "kubernetes_secret_v1" "credentials_overwrite" {
  metadata {
    name      = "n8n-credentials-overwrite"
    namespace = module.n8n.namespace
  }

  data = {
    "credentials-overwrite.json" = var.credentials_overwrite_json
  }
}

module "n8n" {
  # ...

  n8n_credentials_overwrite_secret_ref = {
    name = kubernetes_secret_v1.credentials_overwrite.metadata[0].name
    # key defaults to "credentials-overwrite.json"
  }
}
```

The module mounts that key read-only on main, worker and webhook processor
pods and points n8n at the file. The module takes the Secret's name, not the
JSON. If you create the Secret with Terraform as above, the JSON is still
stored in your own state.

n8n reads the file at startup, and updating the Secret does not restart any
pod. Restart the deployments after every change:

```bash
kubectl rollout restart \
  deployment/n8n-main \
  deployment/n8n-worker \
  deployment/n8n-webhook-processor \
  -n <namespace>
```

If you use `n8n_worker_pools`, restart the pool deployments too:

```bash
kubectl rollout restart deployment \
  -l app.kubernetes.io/component=worker-group \
  -n <namespace>
```

The module does not configure `CREDENTIALS_OVERWRITE_PERSISTENCE`. It applies
to overwrites submitted through n8n's HTTP endpoint, which can supersede the
file.

## External Secrets

n8n's
[External Secrets](https://docs.n8n.io/administer/manage-credentials/use-external-secret-stores)
feature reads workflow credential values from an external vault at runtime. It
needs a license with the `feat:externalSecrets` entitlement. It does not
change how the module stores its own secrets.

You connect a vault in the n8n UI under **Settings > External Secrets**.
Terraform cannot create that connection.

| Input | Default | Effect |
| --- | --- | --- |
| `n8n_external_secrets_enabled` | `true` | `false` removes the feature and its settings page, even on a license that includes it. |
| `n8n_external_secrets_update_interval` | `null` | Seconds between refreshes. `null` keeps n8n's default of 300. |

### Use AWS Secrets Manager without access keys

```hcl
module "n8n" {
  # ...

  n8n_external_secrets_aws_enabled      = true
  n8n_external_secrets_aws_secret_names = ["prod/n8n/stripe", "prod/n8n/hubspot"]
}
```

This grants the n8n pods' Pod Identity role read access to the named secrets.
In the n8n UI, choose the `autoDetect` authentication method instead of
entering IAM user keys.

- List secret names, not ARNs.
- The list must not be empty and must not contain wildcards. n8n reads every
  secret its role can reach, so this list is the only limit on what a vault
  connection sees.
- The plan warns if a named secret is one that this module manages.

n8n's other vault providers (HashiCorp Vault, Infisical, Azure Key Vault, GCP
Secret Manager, 1Password) are configured entirely in n8n.
