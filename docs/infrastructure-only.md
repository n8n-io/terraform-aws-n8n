# Infrastructure-only mode

By default one `terraform apply` builds the AWS infrastructure and installs
n8n into the cluster. Use infrastructure-only mode when Terraform owns AWS and
a cluster operator owns everything behind the Kubernetes API, with Helm, Argo
CD or Flux.

```hcl
module "n8n" {
  # ...
  create_kubernetes_resources = false
}
```

The module then makes no call to the Kubernetes API. It still creates the AWS
resources, including the IAM roles and Pod Identity associations that the
controllers and n8n use. The operator installs the controllers and n8n from
the `n8n_helm_values` output.

For a runnable configuration with the steps in order, see
[`examples/infrastructure-only`](../examples/infrastructure-only/).

## Before you choose this mode

- **New deployments only.** Setting the toggle to `false` on a running
  deployment makes Terraform uninstall n8n and the controllers and delete the
  Secrets it created. If the module created the namespace
  (`create_namespace = true`, the default), Terraform deletes it with
  everything in it, including Secrets you named through a `*_secret_ref`
  input. Nothing is handed over, and setting the toggle back to `true` does
  not adopt a release the operator installed. Back up the n8n encryption key
  outside the cluster before you change the toggle.
- **The operator owns the application secrets.** The module generates no
  encryption key and no task runner token. Losing the encryption key makes
  every credential stored in n8n unreadable, so back it up.
- **The operator owns cluster teardown.** Terraform does not know about a load
  balancer or volume that an operator-installed controller created. See
  [Teardown](#teardown).
- **The toggle overrides the other cluster inputs without a warning.** See
  [What the module creates and skips](#what-the-module-creates-and-skips).
- **Plan-time checks cover less.** The plan still fails on an n8n image below
  3.x and on a chart that cannot render worker pools, but only for the
  `n8n_chart_version` the module was given. It cannot see which chart the
  operator installs.
- **The providers are still downloaded.** `terraform init` installs the
  `kubernetes`, `helm` and `time` providers. Your configuration needs no
  `provider "kubernetes"` or `provider "helm"` block and no cluster
  credentials.

Test the whole flow in an environment of your own, with your tooling, before
you rely on it.

## What the module creates and skips

The module skips everything it would create through the Kubernetes API:

- the Load Balancer Controller, Cluster Autoscaler, metrics-server and KEDA
  Helm releases
- the `gp3` StorageClass
- the namespace, the Secrets and the ServiceAccount
- the n8n Helm release
- the webhook HorizontalPodAutoscaler, both PodDisruptionBudgets and the
  Ingress
- the optional `redis_exporter`

It also skips the Route 53 alias records, because they point at the Ingress's
load balancer. Every other AWS resource follows the input that already controls it:

| AWS resource | Controlled by |
| --- | --- |
| EKS cluster, node group, Pod Identity Agent add-on | `create_eks`. On an existing cluster the agent must already be installed. |
| EBS CSI driver add-on and its IAM role | `create_ebs_csi` |
| RDS PostgreSQL | `create_database` |
| ElastiCache Redis | `create_elasticache` |
| S3 bucket | `create_s3_bucket` |
| IAM role and Pod Identity association for n8n's S3 access | Always created |
| IAM roles and Pod Identity associations for the Load Balancer Controller and Cluster Autoscaler | Always created on a cluster the module creates. On an existing cluster, `install_lbc` and `install_cluster_autoscaler`. |
| ACM certificate and its Route 53 validation records | `route53_zone_id`. With `certificate_arn` the module creates no certificate and passes yours through. |

On an existing cluster, set `install_lbc` or `install_cluster_autoscaler` to
`false` when that controller already runs there with its own IAM binding. EKS
allows one role per ServiceAccount.

The toggle overrides these inputs, whatever they are set to: `install_lbc`,
`install_cluster_autoscaler`, `install_metrics_server`, `install_keda`,
`create_namespace`, `create_ingress`, `n8n_webhook_hpa_enabled`,
`n8n_webhook_pdb_enabled`, `n8n_worker_pdb_enabled`, `lbc_pdb_enabled`,
`redis_exporter_enabled` and the StorageClass half of `create_ebs_csi`.

## Inputs that behave differently

| Input | Behavior in this mode |
| --- | --- |
| `n8n_license_key`, `n8n_encryption_key` | Must be `null`. The plan fails otherwise. |
| `n8n_license_key_secret_ref`, `n8n_license_cert_secret_ref` | Optional. Set at most one. With neither set, the values name the Secret `n8n-enterprise-secrets`. |
| `ingress_scheme`, `alb_ssl_policy`, `ingress_annotations`, `alb_inbound_cidrs`, `alb_inbound_prefix_list_ids` | Applied to nothing. The plan warns when one is set. Put them on your own Ingress. |
| `db_password`, `redis_auth_token` | Accepted for an external database or Redis, stored in Terraform state, and returned through the outputs of the same name for you to copy into the Secrets below. To keep them out of state, create the Secrets yourself and set `db_password_secret_ref` or `redis_auth_token_secret_ref`. |
| Every other input | Unchanged. Inputs that configure n8n shape the `n8n_helm_values` output. Inputs that size or protect AWS resources act on those resources. |

A literal `redis_auth_token` also adds a `checksum/redis-auth-token` pod
annotation to the values. It is a SHA-256 digest that rolls the pods when the
token changes, not the token.

## Cluster access for the operator

The cluster uses EKS access entries. Only the identity that ran
`terraform apply` is a cluster administrator. An operator with a different
identity needs an access entry, which the module does not create. Declare
`aws_eks_access_entry` and `aws_eks_access_policy_association` next to the
module call, using the `cluster_name` output.

The operator also needs network access to the API server. See
`cluster_endpoint_public_access` and `cluster_endpoint_public_access_cidrs`.

## Controllers the operator installs

The IAM side is ready. Each Pod Identity association binds one namespace and
one ServiceAccount name, so the controller must run under exactly that name.
No role ARN annotation is needed.

| Controller | Namespace | ServiceAccount | Chart |
| --- | --- | --- | --- |
| AWS Load Balancer Controller | `kube-system` | `aws-load-balancer-controller` | `aws-load-balancer-controller` from `https://aws.github.io/eks-charts`, version `lbc_chart_version` |
| Cluster Autoscaler | `kube-system` | `cluster-autoscaler` | `cluster-autoscaler` from `https://kubernetes.github.io/autoscaler`, version `cluster_autoscaler_chart_version` |
| metrics-server | `kube-system` | No AWS access needed | `metrics-server` from `https://kubernetes-sigs.github.io/metrics-server/`, version `metrics_server_chart_version` |
| KEDA | `keda` | No AWS access needed | `keda` from `https://kedacore.github.io/charts`, version `keda_chart_version` |

The Load Balancer Controller needs the cluster name and the VPC ID. The
Cluster Autoscaler needs the cluster name, the region, and
`rbac.serviceAccount.name=cluster-autoscaler`. The full values the module
would pass are in
[`modules/controllers/controllers.tf`](../modules/controllers/controllers.tf)
and [`modules/controllers/keda.tf`](../modules/controllers/keda.tf).

- **Install KEDA before n8n.** The n8n values render a `ScaledObject` for the
  workers.
- **KEDA must be able to read Secrets in the n8n namespace** when Redis uses
  an AUTH token. This is the KEDA chart's default.
- **Do not install a second EBS CSI driver.** The module installs it as an EKS
  add-on while `create_ebs_csi = true` (the default). With `false`, providing
  a driver is yours.
- **Create a default StorageClass if other workloads need volumes.** The module
  creates none in this mode. Use the provisioner `ebs.csi.aws.com`. n8n itself
  needs no volume.

## Secrets the operator creates

Create these in the namespace from the `namespace` output before you install
n8n. The Helm values hold only the names.

| Secret | Key | Content | Needed when |
| --- | --- | --- | --- |
| `n8n-enterprise-secrets` | `N8N_ENCRYPTION_KEY` | A key you generate, 64 hexadecimal characters | `n8n_encryption_key_secret_ref` is not set |
| `n8n-enterprise-secrets` | `N8N_LICENSE_ACTIVATION_KEY` | Your n8n license key | Neither license reference input is set |
| The name in `n8n_license_key_secret_ref` | Its `key`, default `license-key` | Your n8n license key | `n8n_license_key_secret_ref` is set |
| The name in `n8n_license_cert_secret_ref` | Its `key`, default `cert` | Your base64-encoded offline license certificate | `n8n_license_cert_secret_ref` is set |
| `n8n-task-runner-token` | `N8N_RUNNERS_AUTH_TOKEN` | A random token you generate | `n8n_task_runners_enabled = true`, the default |
| `n8n-enterprise-db-secret` | `password` | The `db_password` output | `db_password_secret_ref` is not set |
| `n8n-enterprise-redis-secret` | `password` | The `redis_auth_token` output | Redis AUTH is active and `redis_auth_token_secret_ref` is not set |
| `n8n-ca-bundle-secret` | `ca.crt` | The PEM you passed as `n8n_extra_ca_pem` | `n8n_extra_ca_pem` is set |

- Generate the encryption key and the runner token with
  `openssl rand -hex 32 | tr -d '\n'`. Store every value with no trailing
  newline.
- Generate the encryption key once and back it up before you create the
  Secret. A key generated again on a retry does not match the one already
  stored.
- To use Secret names of your own, set the matching `*_secret_ref` input. The
  values then carry your name and key.
- With `n8n_image_pull_secrets` set, the chart creates no ServiceAccount.
  Create the ServiceAccount `n8n-enterprise-pull` yourself and attach the pull
  secrets to it.
- With `db_password_write_only = true`, the `db_password` output is `null`.
  Take the password from the source that feeds `db_password_wo`.

### Restoring a database snapshot

When you restore with `db_snapshot_identifier`, the Secret must hold the
encryption key that the snapshot's instance ran under. With any other key the
workflows come back and every credential in them is unreadable. The module
cannot warn about this in this mode, because it never reads the Secret.

## The n8n release

`terraform output` only reads the outputs of your root module, so re-export
the values and the chart coordinates next to your module call:

```hcl
output "n8n_helm_values" {
  value     = module.n8n.n8n_helm_values
  sensitive = true
}

output "n8n_chart_repository" {
  value = module.n8n.n8n_chart_repository
}

output "n8n_chart_version" {
  value = module.n8n.n8n_chart_version
}
```

After `terraform apply`, write the values to a new file that only you can
read:

```bash
VALUES_FILE=$(mktemp)
terraform output -raw n8n_helm_values > "$VALUES_FILE"
```

To leave no file at all, pipe the output to `helm` with `--values -`, as the
[example](../examples/infrastructure-only/README.md) does.

Install the chart from the `n8n_chart_repository` output at the
`n8n_chart_version` output. The values are valid for that chart version only.
Use these fixed coordinates:

| Setting | Value | Why |
| --- | --- | --- |
| Release name | `n8n` | The Deployment and Service names on this page derive from it. |
| Namespace | The `namespace` output | The S3 Pod Identity association binds this namespace. |
| ServiceAccount | Set by the values: `n8n-enterprise`, or `n8n-enterprise-pull` when `n8n_image_pull_secrets` is set | The same association binds this name. With another name n8n gets no S3 credentials. |

Handle the values with care:

- **They are sensitive.** `n8n_otel_exporter_otlp_headers`,
  `n8n_log_streaming_destinations` and any literal credential in
  `n8n_extra_env` render into them. Check the file before you commit it to a
  Git repository that Argo CD or Flux reads.
- **Read them after apply.** They embed endpoints that are unknown at plan
  time.

## Objects outside the chart

On the default path the module creates these objects beside the release. The
chart does not render them from these values, so the operator creates them.

| Object | What to create |
| --- | --- |
| Webhook autoscaler | A `HorizontalPodAutoscaler` named `n8n-webhook-processor` for the Deployment of the same name, on CPU utilization, between `n8n_webhook_hpa_min_replicas` and `n8n_webhook_hpa_max_replicas`. It needs metrics-server. |
| Webhook disruption budget | A `PodDisruptionBudget` with `maxUnavailable: 1` selecting `app.kubernetes.io/name: n8n`, `app.kubernetes.io/component: webhook-processor`, `app.kubernetes.io/instance: n8n` |
| Worker disruption budget | The same with `app.kubernetes.io/component: worker` |
| Ingress | One Ingress routing the webhook path prefixes to the Service `n8n-webhook-processor` and everything else to `n8n-main`, both on port `5678` |

Build the Ingress from these outputs so it matches what n8n serves:
`certificate_arn`, `n8n_service_name`, `n8n_webhook_service_name`,
`n8n_service_port` and `n8n_webhook_path_prefixes`. Route every prefix in
that list to the webhook Service. The main pods serve none of them. See
[Ingress](./ingress.md) for the annotations the module uses, including the
session stickiness the editor needs.

After the load balancer exists, create the DNS record for `n8n_domain` and for
each name in `n8n_additional_domains`. The module creates the certificate
validation records, but no alias record.

## Teardown

Remove the cluster side first, while the controllers and nodes are healthy:

1. Stop Argo CD or Flux from recreating what you delete.
2. Delete the Ingress and any Service of type `LoadBalancer`. Wait until the
   load balancer, its target groups and its security groups are gone.
3. Uninstall n8n. Delete or keep volumes on purpose. A StorageClass with the
   reclaim policy `Delete` removes the volume with its claim.
4. Uninstall the controllers.
5. Run `terraform destroy`.

A load balancer or security group that a controller left behind blocks the
deletion of the VPC. [Destroy and cleanup](./destroy-cleanup.md) shows how to
find and remove such leftovers.
