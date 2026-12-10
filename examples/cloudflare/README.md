# Cloudflare DNS example

The same deployment as [`small`](../small/README.md), for a domain hosted in Cloudflare. The example issues the ACM certificate, validates it with Cloudflare DNS records, and creates the CNAME for `n8n_domain`.

## Prerequisites

- An n8n license key, as for `small`.
- A Cloudflare zone for the parent domain, and its zone ID (on the zone's Overview page).
- A Cloudflare API token with **Zone:DNS:Edit** permission on that zone. Create one at <https://dash.cloudflare.com/profile/api-tokens>.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, cloudflare_zone_id,
# cloudflare_api_token and n8n_license_key

terraform init
terraform apply -compact-warnings
```

The load balancer takes about five minutes to become reachable after the apply finishes.

## Use the Cloudflare proxy

The CNAME is created with `proxied = false`. To route traffic through Cloudflare's proxy:

1. Set `proxied = true` on `cloudflare_record.n8n_cname` in `dns.tf`.
2. Set the zone's SSL/TLS mode to **Full (strict)**.
3. Set `n8n_proxy_hops = 2`. Cloudflare adds its own `X-Forwarded-For` entry, and with the default of 1, n8n records Cloudflare's addresses as the client IPs.
4. Pass the module's `alb_inbound_cidrs` input in `main.tf`, set to [Cloudflare's IP ranges](https://www.cloudflare.com/ips/). Otherwise a caller that reaches the load balancer directly can forge its client IP.

See [docs/tls-proxy.md](../../docs/tls-proxy.md).

## Serve more than one hostname

This example issues a certificate for `n8n_domain` only and does not pass `n8n_additional_domains` to the module. To add hostnames, either use `small` on Route 53, or extend this example:

1. In `dns.tf`, request a certificate whose subject alternative names cover every hostname.
2. Widen the `for_each` on `cloudflare_record.cert_validation` from `toset([var.n8n_domain])` to the full set of names. Keep it keyed by domain name.
3. Add a CNAME for each hostname.
4. Pass the extra names to the module's `n8n_additional_domains`, which adds the Ingress rules.

The plan then warns that the module cannot check the certificate you supplied. Ignore the warning once the names match.

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`.

## Production considerations

The same as [`small`](../small/README.md#production-considerations). This example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
