# Shared responsibility

The module creates the AWS infrastructure for n8n and installs n8n on it. It does not run the whole platform. This page lists what the module does and what stays with you.

To hand a whole layer to your own infrastructure, such as the database, Redis, the cluster or the bucket, see [Customer-managed infrastructure](./customer-managed-infrastructure.md). For a layer you bring, everything about it is yours.

| Area | The module | You |
|---|---|---|
| Cluster security | Creates the EKS cluster and node group. Encrypts Kubernetes Secrets with a KMS key by default. | Restrict the public API endpoint. Enable GuardDuty, Security Hub and Pod Security admission. Write any `NetworkPolicy` objects. |
| Network and DNS | Uses your VPC and subnets. Creates the ALB Ingress. With `route53_zone_id`, issues the certificate and creates the alias record. | The VPC, NAT gateways, egress firewalling and VPC endpoints. DNS and the certificate when you pass `certificate_arn`. |
| Secrets | Generates the database password, the n8n encryption key, the Redis AUTH token and the task runner token. | Secure the Terraform state backend. Keep secrets out of state with the `*_secret_ref` inputs. |
| Backups | Enables RDS automated backups (7 days) and daily ElastiCache snapshots (1 day). | Back up the n8n encryption key. Restore drills, cross-region copies, S3 versioning, and backups of an external database or Redis. |
| Upgrades | Applies the n8n chart and image versions you set. | Back up before an upgrade, and roll back the database if it fails. |
| Monitoring | Exposes n8n's Prometheus metrics endpoint and an optional `redis_exporter`. Installs KEDA and metrics-server for autoscaling. | Prometheus, Grafana, log shipping, alarms and dashboards. |
| Support | Maintained as open source by the n8n Enterprise Deployments team. | n8n's enterprise Support offering does not cover the module. Use GitHub issues. |

## Cluster security

- The public API endpoint is open to `0.0.0.0/0` by default. Narrow or close it with `cluster_endpoint_public_access`, `cluster_endpoint_public_access_cidrs` and `cluster_endpoint_private_access`.
- `eks_secrets_encryption_enabled` (default `true`) encrypts Kubernetes Secrets with a customer managed KMS key.
- `eks_network_policy_enabled` (default `false`) turns on NetworkPolicy enforcement. The module creates no policies. Enforcement applies to every policy already in the cluster, so check other namespaces first. See [Networking](./networking.md).
- With `create_eks = false`, the cluster owner manages all of this.

## Network and DNS

- The module creates no NAT gateway, egress firewall or VPC endpoint. Outbound traffic depends on the VPC you bring.
- With `certificate_arn`, you issue the certificate and create the DNS record. See [`examples/cloudflare`](../examples/cloudflare/) and [`examples/godaddy`](../examples/godaddy/).
- With `create_ingress = false` and `route53_zone_id`, the module still issues the certificate. You create the DNS record for your own load balancer.

## Secrets and Terraform state

Every secret the module generates or receives as a plain value is stored in Terraform state. Encrypt the state backend and restrict access to it.

To keep a secret out of state, create a Kubernetes Secret yourself and reference it:

| Secret | Input |
|---|---|
| License key | `n8n_license_key_secret_ref` |
| Offline license certificate | `n8n_license_cert_secret_ref` |
| n8n encryption key | `n8n_encryption_key_secret_ref` |
| Credential overwrites | `n8n_credentials_overwrite_secret_ref` |
| External database password | `db_password_secret_ref` |
| External Redis AUTH token | `redis_auth_token_secret_ref` |
| OTLP exporter headers | `n8n_otel_exporter_otlp_headers_secret_ref` |

Every secret the module generates is in state: the n8n encryption key (unless you set `n8n_encryption_key_secret_ref` or `create_kubernetes_resources = false`), the RDS password (unless you set `db_password_write_only = true`), the Redis AUTH token (when the module creates Redis with AUTH on), and the task runner token (unless `create_kubernetes_resources = false`). See [Database](./database.md).

`n8n_otel_exporter_otlp_headers` and `n8n_log_streaming_destinations` are also written to ConfigMaps. Anyone who can read ConfigMaps in the n8n namespace can read them.

See [Secrets](./secrets.md).

## Backups

- `db_backup_retention_period` sets RDS backup retention. `0` disables backups. `db_snapshot_identifier` restores from a snapshot.
- `redis_snapshot_retention_limit` sets ElastiCache snapshot retention. `0` disables snapshots.
- The bucket is not versioned.
- Copy the `n8n_encryption_key` output somewhere safe outside Terraform state. Without the key, stored credentials cannot be read. With `n8n_encryption_key_secret_ref` or `create_kubernetes_resources = false` the output is `null`; back up the key from your own Secret.

See [Database](./database.md) for deletion protection.

## Upgrades

A failed upgrade does not roll back the database. See [Upgrading n8n](./upgrading-n8n.md#rolling-back).

## Infrastructure-only mode

With `create_kubernetes_resources = false`, the module makes no call to the Kubernetes API. Everything it would create through that API becomes yours: the controllers, the Secrets, the Ingress and the n8n release, plus the DNS records for the load balancer. The module still manages the EKS add-ons, which follow `create_eks` and `create_ebs_csi`. The module generates no encryption key and no task runner token. See [Infrastructure-only mode](./infrastructure-only.md).
