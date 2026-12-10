# Infrastructure-only example

Terraform creates the AWS infrastructure for n8n and stops there. A cluster operator then installs the controllers and n8n with their own tooling, such as Helm, Argo CD or Flux.

**`terraform apply` alone does not give you a running n8n.** This README is the walkthrough for the steps after it. [docs/infrastructure-only.md](../../docs/infrastructure-only.md) is the reference for every object the operator creates.

## How it differs from small

- `create_kubernetes_resources = false`. Terraform makes no call to the Kubernetes API, and this configuration has no `kubernetes` or `helm` provider block.
- Redis has TLS and an AUTH token on (`redis_transit_encryption_enabled = true`). Set it to `false` to match `small`.
- There is no `n8n_license_key` input. The operator creates the license Secret.

Use this mode for new deployments only. Setting `create_kubernetes_resources = false` on a running deployment makes Terraform uninstall n8n and the controllers and delete the Secrets it created. If the module created the namespace, Terraform deletes that too, with everything in it.

## What Terraform creates

- The VPC, as in `small`.
- The EKS cluster, node group and EKS add-ons, including the EBS CSI driver.
- RDS PostgreSQL and the S3 bucket.
- ElastiCache Redis as a one-node replication group with TLS, an AUTH token and encryption at rest. Its certificate chains to Amazon Root CA 1, so n8n and KEDA need no CA bundle.
- The ACM certificate, validated through Route 53.
- The IAM roles and Pod Identity associations for n8n's S3 access, the EBS CSI driver, the AWS Load Balancer Controller and the Cluster Autoscaler.

## What the operator creates

- The AWS Load Balancer Controller, Cluster Autoscaler, metrics-server and KEDA.
- The namespace and the Kubernetes Secrets.
- The n8n Helm release.
- The webhook autoscaler, two PodDisruptionBudgets and the Ingress.
- The DNS record for `n8n_domain`.

## Prerequisites

- A Route 53 hosted zone for the parent domain, and its zone ID.
- `kubectl` and `helm`, for the steps after the apply.
- An identity with access to the cluster. The identity that runs `terraform apply` is a cluster administrator. Any other identity needs an EKS access entry, which this example does not create.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain and route53_zone_id

terraform init
terraform apply -compact-warnings
```

## After apply

These steps use `kubectl` and `helm`. Use the equivalent in your own tooling.

1. Connect to the cluster:

   ```bash
   $(terraform output -raw kubectl_config_command)
   ```

2. Install the controllers. Install KEDA before n8n. The IAM bindings already exist and expect the ServiceAccounts `aws-load-balancer-controller` and `cluster-autoscaler`, both in `kube-system`. The `cluster_name` and `vpc_id` outputs carry what the Load Balancer Controller chart needs. For charts, versions and values, see "Controllers the operator installs" in [docs/infrastructure-only.md](../../docs/infrastructure-only.md).

3. Create the namespace, then write each secret value to a file in a private directory. This keeps the values out of process arguments. No file may end in a newline, because `kubectl --from-file` stores the bytes exactly.

   ```bash
   NS=$(terraform output -raw namespace)
   kubectl create namespace "$NS"

   umask 077
   SECRETS_DIR=$(mktemp -d)

   openssl rand -hex 32 | tr -d '\n' > "$SECRETS_DIR/encryption-key"
   openssl rand -hex 32 | tr -d '\n' > "$SECRETS_DIR/runner-token"
   terraform output -raw db_password > "$SECRETS_DIR/db-password"
   ```

   Put your n8n license key in `$SECRETS_DIR/license-key` yourself, with no trailing newline and without passing it on a command line.

   **Back up `$SECRETS_DIR/encryption-key` now**, to your password manager or secret store. n8n encrypts every stored credential with it. If you lose it, those credentials are unreadable. In this mode Terraform never holds the key, so the `n8n_encryption_key` output is null. Until you back it up, this file is the only copy.

4. Create the Secrets:

   ```bash
   kubectl -n "$NS" create secret generic n8n-enterprise-secrets \
     --from-file=N8N_ENCRYPTION_KEY="$SECRETS_DIR/encryption-key" \
     --from-file=N8N_LICENSE_ACTIVATION_KEY="$SECRETS_DIR/license-key"

   kubectl -n "$NS" create secret generic n8n-task-runner-token \
     --from-file=N8N_RUNNERS_AUTH_TOKEN="$SECRETS_DIR/runner-token"

   kubectl -n "$NS" create secret generic n8n-enterprise-db-secret \
     --from-file=password="$SECRETS_DIR/db-password"
   ```

   With Redis AUTH on (the default here), also create the Redis Secret. Skip it if you set `redis_transit_encryption_enabled = false`.

   ```bash
   terraform output -raw redis_auth_token > "$SECRETS_DIR/redis-auth-token"
   kubectl -n "$NS" create secret generic n8n-enterprise-redis-secret \
     --from-file=password="$SECRETS_DIR/redis-auth-token"
   ```

   If you set `n8n_extra_ca_pem`, also create `n8n-ca-bundle-secret` from the same PEM, under the key `ca.crt`. Here `ca.pem` is a file holding that PEM:

   ```bash
   kubectl -n "$NS" create secret generic n8n-ca-bundle-secret \
     --from-file=ca.crt=ca.pem
   ```

   Running pods do not pick up a change to this Secret. When you change `n8n_extra_ca_pem`, update the Secret and then install the new `n8n_helm_values`, which rolls the pods. If you change the Secret without changing the input, restart the Deployments yourself with `kubectl -n "$NS" rollout restart deployment`.

   If a command fails, rerun only that command with the same `$SECRETS_DIR`. Do not generate the files again: a new encryption key would not match the one in `n8n-enterprise-secrets` or your backup. When every Secret exists, run `rm -rf "$SECRETS_DIR"`.

   To use a secret store with the External Secrets Operator instead of files, see "Secrets the operator creates" in [docs/infrastructure-only.md](../../docs/infrastructure-only.md).

5. Install n8n. The release name must be `n8n` and the namespace must be the one above, because the S3 access is bound to them. Install exactly the chart version in the output, because the values are written for it.

   ```bash
   CHART_REPOSITORY=$(terraform output -raw n8n_chart_repository)
   CHART_VERSION=$(terraform output -raw n8n_chart_version)

   terraform output -raw n8n_helm_values |
     helm upgrade --install n8n "$CHART_REPOSITORY/n8n" \
       --version "$CHART_VERSION" --namespace "$NS" --values -
   ```

   The command assumes an OCI repository, which is the default. For an `https://` repository, use `--repo "$CHART_REPOSITORY" n8n` instead.

   The values go to Helm on standard input, so no copy is left on disk. If your tooling needs a file, for example for Argo CD or Flux, write it to a new file that only you can read, and check it before you commit it to Git. The values can hold sensitive settings. See "The n8n release" in [docs/infrastructure-only.md](../../docs/infrastructure-only.md).

6. Create the webhook autoscaler, the two PodDisruptionBudgets and the Ingress, then the DNS record that points `n8n_domain` at the load balancer. See "Objects outside the chart" in [docs/infrastructure-only.md](../../docs/infrastructure-only.md). Use these outputs:

   - `certificate_arn`: the certificate for the Ingress.
   - `n8n_service_name`, `n8n_webhook_service_name`, `n8n_service_port` and `n8n_webhook_path_prefixes`: where the Ingress routes.

7. Optionally, check the deployment with [`tests/scripts/smoke-test.sh`](../../tests/scripts/smoke-test.sh). Run it with `SMOKE_SKIP_STORAGECLASS=true` unless you created a default `gp3` StorageClass. This mode creates none.

## Teardown

Remove the cluster side first, while the controllers are still running: the Ingress, then n8n, then the controllers. Wait until the load balancer is gone. A load balancer left behind blocks the deletion of the VPC.

```bash
terraform destroy
```

## Production considerations

The same as [`small`](../small/README.md#production-considerations). This example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
