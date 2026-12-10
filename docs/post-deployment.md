# After you deploy

Do these steps after the first `terraform apply`.

## Back up the encryption key

n8n encrypts stored credentials with this key. If you lose it, those credentials cannot be recovered.

```bash
terraform output -raw n8n_encryption_key
```

Store the value outside Terraform state. Your root module must re-export the module's `n8n_encryption_key` output for this command to work.

If you set `n8n_encryption_key_secret_ref` or `create_kubernetes_resources = false`, the output is `null`. Back up the key from your own Secret instead.

When the module creates the database, back up `db_password` the same way. With `db_password_write_only = true` that output is `null`; back up the password from the source that supplies `db_password_wo`.

## Wait for the ALB

The load balancer takes about 5 minutes to become reachable after the apply.

```bash
terraform refresh
terraform output -raw alb_hostname
kubectl get ingress n8n-ingress -n n8n
```

## Point your domain at n8n

**With `route53_zone_id`:** the module created the alias record. Check that it resolves:

```bash
dig +short n8n.yourdomain.com
```

**With your own `certificate_arn`:** add a CNAME at your DNS provider.

| Type  | Name                      | Value                                                  | TTL |
| ----- | ------------------------- | ------------------------------------------------------ | --- |
| CNAME | `n8n` (or your subdomain) | ALB hostname from `terraform output -raw alb_hostname` | 300 |

## Access n8n and activate your license

Open `https://n8n.yourdomain.com` and create the owner account. Then select **Settings** > **License** and enter your activation key.

If you deployed with `n8n_license_cert_secret_ref`, there is no key to enter. The certificate in your Secret activated the license when the pods started. Confirm it in **Settings** > **License**, or run:

```bash
kubectl -n <namespace> exec deploy/n8n-main -- n8n license:info
```

See [License](./license.md) for offline activation and certificate renewal.
