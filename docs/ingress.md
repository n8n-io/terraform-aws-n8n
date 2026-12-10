# Ingress

By default the module creates one internet-facing ALB Ingress. It routes the
webhook path prefixes to the webhook processors and everything else to the
main pods, and it manages the Route 53 alias record for `n8n_domain`.

This page covers two things:

- [Customize the module's Ingress](#customize-the-modules-ingress) with a few
  inputs. Try this first.
- [Bring your own Ingress](#bring-your-own-ingress) with
  `create_ingress = false`, for example to put webhooks on a public ALB and
  the editor on an internal one.

Running Istio? See [istio-ingress.md](./istio-ingress.md). Running a proxy,
WAF or CDN in front of the ALB? See [tls-proxy.md](./tls-proxy.md).

## Customize the module's Ingress

| Input | Use it to |
| --- | --- |
| `ingress_scheme` | Make the whole deployment private: `internal` instead of `internet-facing` (default). |
| `alb_inbound_cidrs`, `alb_inbound_prefix_list_ids` | Restrict which sources reach a public ALB. Both default to `[]` (open). |
| `alb_ssl_policy` | Change the HTTPS listener's TLS policy. Default `ELBSecurityPolicy-TLS13-1-2-2021-06`. |
| `ingress_annotations` | Set any other AWS Load Balancer Controller annotation. Merged over the module's defaults; your value wins. |

```hcl
module "n8n" {
  # ...

  # Reachable only from the corporate egress ranges.
  alb_inbound_cidrs = ["203.0.113.0/24", "198.51.100.7/32"]

  ingress_annotations = {
    "alb.ingress.kubernetes.io/wafv2-acl-arn"            = aws_wafv2_web_acl.n8n.arn
    "alb.ingress.kubernetes.io/load-balancer-attributes" = "idle_timeout.timeout_seconds=300,access_logs.s3.enabled=true,access_logs.s3.bucket=my-alb-logs"
  }
}
```

### Restricting sources

- **A source restriction also blocks inbound webhooks.** It applies to the
  whole load balancer, not per path. Senders outside the allow-list, such as
  Slack, Stripe or GitHub, get a connection timeout, and nothing appears in
  the n8n logs. Use these inputs when nothing external calls in, or when
  every sender is on a known range. To lock down the editor and keep webhooks
  public, [bring your own Ingress](#bring-your-own-ingress).
- Setting both inputs allows the union of the two. The restriction covers
  port 80 (the HTTPS redirect) as well as 443.
- A restricted ALB is still public. It stays in the public subnets with a
  public DNS name. Use `ingress_scheme = "internal"` when the deployment
  should not be on the internet at all.
- `alb_inbound_cidrs` is IPv4 only. For a dualstack ALB, set the allow-list
  through `ingress_annotations` instead.
- **Check the weight of a prefix list before you use it.** A prefix list
  counts against the rules-per-security-group quota (default 60) by its
  max-entries value, once per listen port, and the ALB listens on 80 and 443.
  Keep `2 x (combined list weight + CIDR count)` at or under the quota, or
  raise quota `L-0EA8095F` first. If the rules do not fit, the controller
  leaves the security group with no ingress rules. The ALB then times out for
  every source while `terraform apply` reports success. Most AWS-managed
  lists are too heavy: the CloudFront origin-facing list weighs 55.
- If you lock yourself out, fix the input and run `terraform apply`. The
  controller reverts hand-edits to the security group.

See [troubleshooting.md](./troubleshooting.md) if a restriction applies but
the ALB still answers everyone, or goes offline for every source.

### Annotations to avoid

- **`alb.ingress.kubernetes.io/target-group-attributes`**: overriding it
  drops the session stickiness that pins a browser to one main pod. The
  editor then loses its connection. Include `stickiness.enabled=true` if you
  set this key.
- **`alb.ingress.kubernetes.io/load-balancer-attributes`**: overriding it
  drops the module's `idle_timeout.timeout_seconds=300`. The ALB then closes
  connections that are idle for 60 seconds. Include it if you set this key.
- **`alb.ingress.kubernetes.io/scheme` and the SSL policy annotation**: use
  `ingress_scheme` and `alb_ssl_policy` instead. If you set both, the
  annotation wins and the plan warns.
- **`alb.ingress.kubernetes.io/inbound-cidrs`**: use `alb_inbound_cidrs`
  instead. If you set both, the annotation wins and the plan warns.
- **`alb.ingress.kubernetes.io/security-groups`**: you then own the ALB's
  security group, and the controller ignores `alb_inbound_cidrs` and
  `alb_inbound_prefix_list_ids`. The plan warns. Put the restriction in your
  own security group rules.

## Bring your own Ingress

Set `create_ingress = false` when the inputs above are not enough. The usual
case is a split: an internet-facing ALB that serves only webhooks, optionally
behind a WAF, and an internal ALB for the editor UI and REST API.

[`examples/split-ingress/`](../examples/split-ingress/) is the complete,
runnable configuration, with the certificate, both alias records and a WAF
hook.

With `create_ingress = false` the module:

- still creates the n8n Services and everything behind them
- still issues the ACM certificate when `route53_zone_id` is set, for your
  Ingresses to use
- stops managing the Ingress and the Route 53 alias record. You create both.

```hcl
module "n8n" {
  # ...
  create_ingress = false

  # Two ALBs need two hostnames. The module issues one certificate covering
  # both, and n8n hands out webhook URLs on the public host.
  route53_zone_id        = var.route53_zone_id
  n8n_additional_domains = [var.webhook_domain]
  n8n_webhook_url        = "https://${var.webhook_domain}"
}

# Public ALB: webhook prefixes only.
resource "kubernetes_ingress_v1" "webhook" {
  metadata {
    name      = "n8n-webhook-public"
    namespace = module.n8n.namespace

    annotations = {
      "alb.ingress.kubernetes.io/scheme"          = "internet-facing"
      "alb.ingress.kubernetes.io/target-type"     = "ip"
      "alb.ingress.kubernetes.io/certificate-arn" = module.n8n.certificate_arn
    }
  }

  spec {
    ingress_class_name = "alb"
    rule {
      host = var.webhook_domain
      http {
        dynamic "path" {
          for_each = module.n8n.n8n_webhook_path_prefixes

          content {
            path      = path.value
            path_type = "Prefix"
            backend {
              service {
                name = module.n8n.n8n_webhook_service_name
                port { number = module.n8n.n8n_service_port }
              }
            }
          }
        }
      }
    }
  }

  # Wait for the Helm release that creates the Services.
  depends_on = [module.n8n]
}
```

The internal Ingress is a second `kubernetes_ingress_v1` with
`scheme = "internal"` on `n8n_domain`. It routes the webhook prefixes to the
webhook Service first, then `/` to `module.n8n.n8n_service_name`.

Route to the Services through these outputs:

| Output | Value | Serves |
| --- | --- | --- |
| `n8n_service_name` | `n8n-main` | Editor UI, REST API |
| `n8n_webhook_service_name` | `n8n-webhook-processor` | Webhooks, forms, waiting resumptions, MCP |
| `n8n_webhook_path_prefixes` | List below | The prefixes that must reach the processors |
| `n8n_service_port` | `5678` | Both |

### Route every webhook prefix

The main pods do not serve production webhooks. Every prefix below must
reach `n8n_webhook_service_name`:

| Prefix | Breaks if misrouted |
| --- | --- |
| `/webhook` | Production webhook triggers |
| `/webhook-waiting` | Wait-node resumption |
| `/form` | Form Trigger nodes |
| `/form-waiting` | Multi-page and waiting forms |
| `/mcp` | MCP server triggers |
| `/webhook-waiting-slack` | Slack human-in-the-loop callbacks |
| `/webhook-waiting-telegram` | Telegram human-in-the-loop callbacks |

- Iterate over `n8n_webhook_path_prefixes`. Do not hardcode the list: the
  output changes as n8n adds endpoints.
- Declare the prefixes before any catch-all `/` rule, on every Ingress that
  has one. That includes the internal one.
- The Slack and Telegram paths are not sub-paths of `/webhook-waiting`. Each
  needs its own rule.

A misrouted request is easy to miss. A `GET` that reaches `n8n-main` returns
the editor HTML with a 200, and a `POST` returns 404.

### Session stickiness

n8n requires session persistence in front of the main pods in a multi-main
setup. The module's Ingress sets a 3-hour load balancer cookie
(`stickiness.enabled=true,stickiness.lb_cookie.duration_seconds=10800` in
`alb.ingress.kubernetes.io/target-group-attributes`). Set the equivalent on
the Ingress that routes to `n8n_service_name`. Without it, the editor loses
its connection.

Webhook traffic to `n8n_webhook_service_name` does not need stickiness.

## Proxy hops

`n8n_proxy_hops` (default `1`) sets `N8N_PROXY_HOPS` on every n8n pod. n8n
uses it to pick the client IP out of `X-Forwarded-For`. Set it whatever
`create_ingress` is.

Count every proxy on the client's path that adds an `X-Forwarded-For` entry.
CloudFront, an ALB and an Istio gateway each add one. A TCP passthrough NLB
adds none.

| Path to n8n | `n8n_proxy_hops` |
| --- | --- |
| Module or caller-owned ALB only | `1` |
| CloudFront, then the ALB | `2` |
| ALB, then an Istio ingress gateway ([istio-ingress.md](./istio-ingress.md)) | `2` |
| A proxy or WAF in front of the ALB that adds `X-Forwarded-For` ([tls-proxy.md](./tls-proxy.md)) | `2` |

- Too low: n8n attributes every request to the nearest extra proxy's IP.
- Too high: a client that reaches an inner proxy directly can forge its IP.
  A value above `1` is only safe when the inner proxy accepts traffic from
  the outer one alone, for example an ALB restricted to CloudFront with
  `alb_inbound_prefix_list_ids`.
- At any value, a caller that bypasses the proxy chain can set its own
  `X-Forwarded-For`. That includes a pod that reaches the n8n Services
  directly.
