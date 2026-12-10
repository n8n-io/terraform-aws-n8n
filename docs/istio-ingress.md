# Istio ingress routing

If your platform runs Istio as its ingress layer, set `create_ingress = false`
and route to n8n with your own `Gateway` and `VirtualService`. This page shows
the routing for a split setup: a public gateway for webhooks and an internal
gateway for the editor UI and REST API.

The module has no Istio input and installs no Istio components. The gateway
install, its load balancer and its versions are yours. For the same split
with ALBs, see [ingress.md](./ingress.md) and
[`examples/split-ingress/`](../examples/split-ingress/).

## Module configuration

```hcl
module "n8n" {
  # ...
  create_ingress = false

  # Two gateways need two hostnames. With route53_zone_id set, the module
  # issues one certificate covering both.
  route53_zone_id        = var.route53_zone_id
  n8n_additional_domains = [var.webhook_domain]
  n8n_webhook_url        = "https://${var.webhook_domain}"
}
```

Set `n8n_webhook_url` to the public host. Otherwise n8n hands out webhook
URLs on the internal host, and external deliveries fail.

The module still creates the n8n Services. It does not create an Ingress or
an alias record. Route to the Services through these outputs:

| Output | Value | Serves |
| --- | --- | --- |
| `n8n_service_name` | `n8n-main` | Editor UI, REST API |
| `n8n_webhook_service_name` | `n8n-webhook-processor` | Webhooks, forms, waiting resumptions, MCP |
| `n8n_webhook_path_prefixes` | See [ingress.md](./ingress.md#route-every-webhook-prefix) | The prefixes that must reach the processors |
| `n8n_service_port` | `5678` | Both |
| `namespace` | The n8n namespace | Addressing the Services |
| `certificate_arn` | The ACM certificate ARN | An AWS load balancer that terminates TLS |

## Route rules

Use two separate gateways. The public gateway has no route to the editor at
all.

- Route every prefix in `n8n_webhook_path_prefixes` to the webhook
  processors, on both gateways. The main pods serve none of them.
- Match each prefix with an `exact` and a `prefix` ending in `/`. A bare
  `prefix: /webhook` also matches `/webhookfoo`.
- `/webhook-waiting-slack` and `/webhook-waiting-telegram` are single paths.
  Match them with `exact` only.
- Replace `<namespace>` below with the value of `module.n8n.namespace`.
- Keep each Gateway and its VirtualService in the same namespace.
- Update the match list when `n8n_webhook_path_prefixes` changes.

### Public gateway

Webhook prefixes only, with no catch-all. A request outside them gets
Envoy's 404.

```yaml
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: n8n-public
spec:
  selector:
    istio: ingressgateway-public # your public gateway's workload selector
  servers:
    - hosts:
        - hooks.example.com
      port:
        number: 443
        name: https
        protocol: HTTPS
      tls:
        mode: SIMPLE
        credentialName: n8n-gateway-tls-public
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: n8n-public
spec:
  hosts:
    - hooks.example.com
  gateways:
    - n8n-public
  http:
    - match:
        - uri:
            exact: /webhook
        - uri:
            prefix: /webhook/
        - uri:
            exact: /webhook-waiting
        - uri:
            prefix: /webhook-waiting/
        - uri:
            exact: /form
        - uri:
            prefix: /form/
        - uri:
            exact: /form-waiting
        - uri:
            prefix: /form-waiting/
        - uri:
            exact: /mcp
        - uri:
            prefix: /mcp/
        - uri:
            exact: /webhook-waiting-slack
        - uri:
            exact: /webhook-waiting-telegram
      route:
        - destination:
            host: n8n-webhook-processor.<namespace>.svc.cluster.local
            port:
              number: 5678
```

### Internal gateway

Webhook prefixes first, then a catch-all for the editor and REST API. Without
the first entry, an in-VPC webhook call reaches `n8n-main`, which returns the
editor HTML with a 200 and runs nothing.

```yaml
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: n8n-internal
spec:
  selector:
    istio: ingressgateway-internal # your internal gateway's workload selector
  servers:
    - hosts:
        - n8n.example.com
      port:
        number: 443
        name: https
        protocol: HTTPS
      tls:
        mode: SIMPLE
        credentialName: n8n-gateway-tls-internal
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: n8n-internal
spec:
  hosts:
    - n8n.example.com
  gateways:
    - n8n-internal
  http:
    # Declared first so it matches before the catch-all.
    - match:
        - uri:
            exact: /webhook
        - uri:
            prefix: /webhook/
        - uri:
            exact: /webhook-waiting
        - uri:
            prefix: /webhook-waiting/
        - uri:
            exact: /form
        - uri:
            prefix: /form/
        - uri:
            exact: /form-waiting
        - uri:
            prefix: /form-waiting/
        - uri:
            exact: /mcp
        - uri:
            prefix: /mcp/
        - uri:
            exact: /webhook-waiting-slack
        - uri:
            exact: /webhook-waiting-telegram
      route:
        - destination:
            host: n8n-webhook-processor.<namespace>.svc.cluster.local
            port:
              number: 5678
    # Catch-all: editor UI and REST API.
    - route:
        - destination:
            host: n8n-main.<namespace>.svc.cluster.local
            port:
              number: 5678
```

## TLS termination

Pick one:

- **An AWS load balancer terminates TLS.** Attach `module.n8n.certificate_arn`
  to its listener. Replace the HTTPS server in each Gateway with a plain HTTP
  server on the port your gateway Service uses:

  ```yaml
  servers:
    - hosts:
        - hooks.example.com
      port:
        number: 8080
        name: http
        protocol: HTTP
  ```

- **Envoy terminates TLS.** Use `tls.mode: SIMPLE` as shown above. Create
  each `credentialName` Secret yourself, with the certificate chain and an
  unencrypted private key. It must be in the namespace of the gateway
  workload the Gateway selects, which can differ from the Gateway's own
  namespace and from the n8n namespace. See
  [Istio's credential namespace requirement](https://istio.io/latest/docs/reference/config/analysis/ist0161/).
  The module does not create these Secrets, and an ACM certificate cannot be
  used for them.

The module requires one of `route53_zone_id` or `certificate_arn` in both
cases, even when Envoy does not use the ACM certificate.

## Proxy hops and session stickiness

### Proxy hops

An Istio ingress gateway adds an `X-Forwarded-For` entry, so it counts as a
hop for `n8n_proxy_hops`. Count the load balancer in front of it only if it
adds an entry too. See [ingress.md](./ingress.md#proxy-hops) for what the
value does.

| Path to n8n | `n8n_proxy_hops` |
| --- | --- |
| ALB, then the Istio gateway | `2` |
| NLB (TCP passthrough), then the Istio gateway | `1` |

- With an NLB, Envoy must see the client's address. NLB target groups of
  target type `ip` turn off client IP preservation by default
  ([AWS docs](https://docs.aws.amazon.com/elasticloadbalancing/latest/network/edit-target-group-attributes.html)).
  Turn on `preserve_client_ip.enabled` on the target group, or PROXY protocol
  v2 on both the NLB and the gateway.
- A value above `1` is only safe when the gateway accepts traffic from its
  load balancer alone. Otherwise a client that reaches the gateway directly
  can forge its IP.
- At any value, a caller that bypasses the gateway can set its own
  `X-Forwarded-For`. That includes a pod that calls the n8n Services
  directly.
- Mesh sidecars do not count.
- Istio's `numTrustedProxies` counts only the proxies in front of Envoy. It
  is not the same number as `n8n_proxy_hops`.

### Session stickiness

n8n requires session persistence in front of the main pods in a multi-main
setup. The `VirtualService` above has none. Add it to the internal route to
`n8n-main`, for example with a `DestinationRule` that uses a cookie-based
`consistentHash`. Sticky sessions on the load balancer in front of the
gateway do not pin a browser to one n8n pod.

The webhook routes need no stickiness.

## WAF

AWS WAFv2 web ACLs attach to Application Load Balancers, not to Network Load
Balancers or Kubernetes Services. You can use one only if the load balancer
in front of your gateway is an ALB.
