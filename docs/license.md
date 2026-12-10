# License

The module deploys n8n Enterprise and needs a license. It does not deploy the
community edition.

## Supply the license

Set exactly one of these inputs:

| Input | Use it when |
| --- | --- |
| `n8n_license_key` | You pass the activation key as a Terraform variable. The module stores it in a Kubernetes Secret, and it is also held in Terraform state. |
| `n8n_license_key_secret_ref` | The activation key is in a Kubernetes Secret you manage. |
| `n8n_license_cert_secret_ref` | The cluster cannot reach n8n's license server. See [Offline activation](#offline-activation). |

Pass `n8n_license_key` from a secrets manager or `TF_VAR_n8n_license_key`. Do
not commit it in a `.tfvars` file.

With `create_kubernetes_resources = false`, the plan rejects `n8n_license_key`
and you may set at most one of the two references. See
[Infrastructure-only mode](./infrastructure-only.md).

## Run a single main on a Business license

The default deployment runs two or more main pods. This needs an Enterprise
license with the `feat:multipleMainInstances` entitlement.

A Business license works with one main:

```hcl
module "n8n" {
  # ...

  n8n_main_hpa_min_replicas = 1
}
```

Workers, webhook processors and their autoscaling are unchanged. For the main
pod:

- The main autoscaler is held at one replica, whatever maximum you set.
- Upgrades stop the main before starting the new one.
- A node drain or other voluntary eviction can stop the only main.

Expect editor, REST API and scheduled trigger downtime during upgrades and
node maintenance, and plan a maintenance window. See
[Single-main maintenance](./upgrading-n8n.md#single-main-maintenance).

## Rolling restarts with more than one main

`n8n_license_detach_floating_on_shutdown` defaults to `false`. Leave it there
when you run more than one main. With `true`, a rolling restart of the main
pods can release the license they share and leave them in a crash loop. See
[Troubleshooting](./troubleshooting.md) for how to recover.

## Offline activation

For an air-gapped or egress-restricted cluster, get an
[offline license certificate](https://docs.n8n.io/deploy/host-n8n/configure-n8n/manage-your-license/#add-a-license-certificate-using-an-environment-variable)
from n8n. Store the base64-encoded certificate in a Kubernetes Secret in the
n8n namespace and reference it:

```hcl
module "n8n" {
  # ...

  n8n_license_key             = null
  n8n_license_cert_secret_ref = { name = "n8n-license-cert", key = "cert" }
}
```

The module sets `N8N_LICENSE_CERT` from the Secret on main, worker and webhook
processor pods. It never reads the Secret's value. While the reference is set,
the plan rejects `N8N_LICENSE_CERT` in `n8n_extra_env`.

Running more than one main still needs `feat:multipleMainInstances` on the
certificate.

### Match the certificate to the instance ID

n8n issues an offline certificate for one instance ID. n8n derives the
instance ID from the encryption key, so every pod in a deployment shares it.
A certificate issued for a different ID does not validate.

- **The deployment is already running.** Run `n8n license:info` on a main pod
  and request the certificate for the `deviceFingerprint` it prints.
- **The certificate is already issued for another ID.** Pin the instance ID.
  The value must be at least 32 characters, or n8n ignores it:

  ```hcl
  n8n_extra_env = [
    { name = "N8N_INSTANCE_ID", value = "<instance ID the certificate was issued for>" },
  ]
  ```

Do not change `n8n_encryption_key` or `n8n_encryption_key_secret_ref` to reach
a particular instance ID. On an existing database, a different key makes every
stored credential unreadable and the pods fail to start.

### Replace or renew the certificate

To replace a certificate, update the Secret and restart the n8n pods, as
described in
[post-deployment](./post-deployment.md#access-n8n-and-activate-your-license).

The module leaves n8n's license auto-renewal on
(`N8N_LICENSE_AUTO_RENEW_ENABLED`). Do not turn it off without asking n8n
first. With auto-renewal off, n8n needs a manual renewal every 10 days, and
that renewal contacts the license server. If you miss one, n8n disables all
licensed features. Ask n8n how your certificate expires
and how to renew it.

### Switch back to a license key

1. Set `n8n_license_key` or `n8n_license_key_secret_ref`, remove
   `n8n_license_cert_secret_ref`, and apply.
2. Wait for the pods to roll.
3. Delete the certificate Secret in a later apply.

If n8n still shows the old license after the rollout, clear the stored
certificate as described under "Change the license tier" in
[Single-main maintenance](./upgrading-n8n.md#single-main-maintenance).

If the Secret is deleted in the same apply, a pod that restarts before the
rollout finishes fails with `CreateContainerConfigError`.
