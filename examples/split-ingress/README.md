# Split-ingress example

The same deployment as [`small`](../small/README.md), with two load balancers in place of one:

- An internet-facing ALB that serves only webhook traffic.
- An internal ALB that serves the editor and REST API.

Use it when you do not want the editor and API reachable from the internet. [docs/ingress.md](../../docs/ingress.md) explains the pattern. This example is a runnable version of it.

```mermaid
flowchart TB
    SaaS["External<br/>SaaS callers"] --> WAF["WAFv2 Web ACL<br/>(optional)"]
    Users["Your users<br/>(UI / API)"] --> VPN["Corporate VPN<br/>in-VPC network"]

    WAF --> PUB["Public ALB<br/>hooks.n8n.example.com"]
    VPN --> INT["Internal ALB<br/>n8n.example.com"]

    PUB -->|"webhook prefixes<br/>no catch-all"| WH["n8n-webhook-processor"]
    INT -->|"webhook prefixes"| WH
    INT -->|"catch-all /"| MAIN["n8n-main<br/>editor UI / REST API"]

    WH --> REDIS["ElastiCache Redis<br/>queue + leader election"]
    MAIN --> REDIS
    REDIS --> WORK["n8n-worker<br/>scaled by KEDA"]

    WORK --> PG["RDS PostgreSQL"]
    WORK --> S3["S3<br/>binary + execution data"]
    WORK --> EXT["External systems"]
```

## How it differs from small

- `create_ingress = false`. The example defines two `kubernetes_ingress_v1` resources in `ingress.tf` and two Route 53 alias records in `dns.tf`.
- One certificate covers both hostnames. The module issues it, because the example sets `n8n_additional_domains`.
- `n8n_webhook_url` points at the public hostname, so the webhook URLs n8n shows in the editor work from the internet.

## Prerequisites

- An n8n license key and a Route 53 hosted zone, as for `small`.
- A network path into the VPC for your users, such as a VPN, Direct Connect, a peered VPC or a bastion. Without one, nobody can reach the editor. Set this up before you apply.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

Both load balancers take about five minutes to become reachable after the apply finishes.

## Hostnames

| Name | Load balancer | Serves | Reachable from |
| --- | --- | --- | --- |
| `n8n.example.com` | Internal | Editor, REST API, webhooks | Inside the VPC or over the VPN |
| `hooks.n8n.example.com` | Internet-facing | Webhooks, forms, waiting resumptions, MCP | Anywhere |

Change the `hooks` label with `webhook_subdomain`.

The record for the internal load balancer is in the public hosted zone. Anyone can resolve the name, but only clients inside the VPC can connect. If the hostname itself is sensitive, move the record to a private hosted zone.

## Which paths go where

Both load balancers send the webhook path prefixes to the webhook processors. The example reads the list from the module's `n8n_webhook_path_prefixes` output:

`/webhook`, `/webhook-waiting`, `/form`, `/form-waiting`, `/mcp`, `/webhook-waiting-slack`, `/webhook-waiting-telegram`

| | Public ALB | Internal ALB |
| --- | --- | --- |
| Webhook prefixes | Webhook processors | Webhook processors |
| Everything else | 404 from the ALB | Main pods (editor, REST API) |

Keep both of these properties if you change `ingress.tf`:

- **The public ALB has no catch-all rule.** A `/` rule would expose the editor to the internet.
- **The internal ALB routes the webhook prefixes too.** Without them, a webhook sent from inside the VPC reaches the main pods, which return `200` with the editor's HTML and run nothing.

## Hardening

| Input | Effect |
| --- | --- |
| `waf_acl_arn` | Attaches a WAFv2 web ACL to the public ALB, for rate limiting and managed rules. |
| `admin_allowed_cidr_blocks` | Restricts the internal ALB to these IPv4 ranges, for example your VPN pool. It replaces the module's `alb_inbound_cidrs`, which does not apply when `create_ingress = false`. |
| `ssl_policy` | TLS policy for both listeners. The default is TLS 1.3 with a 1.2 fallback. |

If `admin_allowed_cidr_blocks` applies cleanly but the ALB still answers everyone, see [docs/troubleshooting.md](../../docs/troubleshooting.md).

## After apply

Follow [After apply](../small/README.md#after-apply) in `small`, then check the split:

```bash
# Webhooks answer publicly. 404 is expected: no workflow is registered at this path.
curl -o /dev/null -w '%{http_code}\n' https://hooks.n8n.example.com/webhook/test

# From outside the VPC, the editor must time out.
curl --max-time 10 -o /dev/null -w '%{http_code}\n' https://n8n.example.com/

# From inside the VPC or on the VPN, it returns 200.
curl -o /dev/null -w '%{http_code}\n' https://n8n.example.com/

# Both ALBs and their schemes.
kubectl get ingress -n n8n
aws elbv2 describe-load-balancers \
  --query 'LoadBalancers[].{Name:LoadBalancerName,Scheme:Scheme}' --output table
```

`tests/scripts/smoke-test.sh` skips its Ingress checks for this example and prints the prefixes your Ingresses must cover.

## Teardown

```bash
terraform destroy
```

## Production considerations

Everything in [`small`](../small/README.md#production-considerations) applies. This example passes the same inputs through. Also review:

| Where | Setting | Default | Production |
| --- | --- | --- | --- |
| `main.tf` (VPC) | `single_nat_gateway` | `true` | `false`, with `one_nat_gateway_per_az = true` |
| `terraform.tfvars` | `admin_allowed_cidr_blocks` | `[]` | Your VPN or bastion range |
| `terraform.tfvars` | `waf_acl_arn` | `null` | A regional WAFv2 ACL with rate limiting |

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
