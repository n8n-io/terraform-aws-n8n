# GoDaddy DNS example

The same deployment as [`small`](../small/README.md), for a domain hosted in GoDaddy. The example issues the ACM certificate, validates it with GoDaddy DNS records, and creates the CNAME for `n8n_domain`.

## Prerequisites

- An n8n license key, as for `small`.
- A domain registered in GoDaddy.
- A GoDaddy API key and secret with DNS write permission. Create them at <https://developer.godaddy.com/keys>. GoDaddy only allows API access for accounts with 10 or more domains or a Discount Domain Club Premier membership.

The provider reads the credentials from `godaddy_api_key` and `godaddy_api_secret`, or from the `GODADDY_API_KEY` and `GODADDY_API_SECRET` environment variables. In production, use the environment variables so the credentials stay out of `terraform.tfvars`.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, godaddy_domain, godaddy_api_key,
# godaddy_api_secret and n8n_license_key

terraform init
terraform apply -compact-warnings
```

The load balancer takes about five minutes to become reachable after the apply finishes.

## Serve more than one hostname

This example issues a certificate for `n8n_domain` only and does not pass `n8n_additional_domains` to the module. To add hostnames, either use `small` on Route 53, or extend this example:

1. In `dns.tf`, request a certificate whose subject alternative names cover every hostname.
2. Widen the `for_each` on `godaddy-dns_record.cert_validation` from `toset([var.n8n_domain])` to the full set of names. Keep it keyed by domain name.
3. Add a CNAME for each hostname.
4. Pass the extra names to the module's `n8n_additional_domains`, which adds the Ingress rules.

The plan then warns that the module cannot check the certificate you supplied. Ignore the warning once the names match.

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`.

## Production considerations

The same as [`small`](../small/README.md#production-considerations). This example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
