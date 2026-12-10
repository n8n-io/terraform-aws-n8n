# Running n8n behind a TLS proxy

Two cases, which you can combine:

- **Outbound.** n8n's calls to the internet pass through a TLS-inspecting
  egress proxy that re-signs certificates with a private CA.
- **Inbound.** A proxy, WAF or CDN sits in front of the module's ALB and
  terminates the client's TLS.

## Outbound: `n8n_extra_ca_pem`

```hcl
module "n8n" {
  # ...
  n8n_extra_ca_pem = file("${path.module}/proxy-ca.pem")

  n8n_extra_env = [
    { name = "HTTPS_PROXY", value = "http://proxy.example.com:3128" },
    { name = "HTTP_PROXY", value = "http://proxy.example.com:3128" },
    { name = "NO_PROXY", value = ".svc,.cluster.local,169.254.170.23" },
  ]
}
```

`n8n_extra_ca_pem` makes the main, worker and webhook processor pods trust
your CA. The module mounts the PEM at `/etc/n8n-certs/ca-bundle.crt` and sets
`NODE_EXTRA_CA_CERTS` to that path. Node adds the certificates to its
built-in roots. It does not replace them.

- Pass certificates only. The plan rejects a private key.
- Do not set `NODE_EXTRA_CA_CERTS` yourself in `n8n_extra_env`,
  `n8n_worker_extra_env` or `n8n_worker_pools[*].extra_env`. The plan rejects
  it while this input is set.
- Changing the PEM restarts every n8n pod.
- The database CA is separate. See [postgresql-tls.md](./postgresql-tls.md).

### Proxy variables

Set `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` through `n8n_extra_env`.

- They reach the n8n containers, not the task runner sidecars.
- They apply to HTTP(S) requests only. PostgreSQL and Redis connections never
  use them, so RDS and ElastiCache need no `NO_PROXY` entry.
- `NO_PROXY` takes hostnames, domain suffixes (a leading `.` or `*.`) and
  exact IP addresses, comma-separated. It does not understand CIDR notation:
  `10.0.0.0/8` does nothing.
- Keep the cluster's service domains (`.svc`, `.cluster.local`) and the EKS
  Pod Identity agent address (`169.254.170.23`) in `NO_PROXY`.
- The module only sets the variables. Each HTTP client decides whether to
  honor them. Node's built-in HTTP stack and the AWS SDK for JavaScript do
  not read them without a proxy agent.
- Credentials in a proxy URL (`http://user:pass@proxy`) are stored in
  plaintext in Terraform state and the Helm release. Prefer a proxy that
  authenticates the cluster by source address.

### Task runner sidecar

The task runner is a separate container. It does not get the CA or
`NODE_EXTRA_CA_CERTS`, so Code nodes that open their own TLS connections do
not trust the private CA. To make the JavaScript runner trust it:

1. Build a runner image that contains the CA file, and set
   `n8n_task_runner_image_repository` to it.
2. Point `NODE_EXTRA_CA_CERTS` at the file in the runner process. Either set
   it in the image (`ENV NODE_EXTRA_CA_CERTS=...`) and add the name to the
   JavaScript runner's `allowed-env` in the launcher config, or set it in
   that runner's `env-overrides`.
3. Mount the edited launcher config with `n8n_task_runner_custom_config`.

The Python runner is not covered.

### Removing or replacing the CA Secret

- Setting the input back to `null` removes the Secret
  (`n8n-ca-bundle-secret`) after the pods stop mounting it. Pods that are
  still shutting down can log a brief `FailedMount` event. It clears when
  they are gone.
- Forcing a replacement of the Secret (`terraform apply -replace`, or a
  tainted resource after a failed create) fails with `AlreadyExists`. Do not
  delete the Secret and retry: that deletes the new Secret too. Re-adopt it
  instead:

  ```bash
  terraform state rm '<module address>.kubernetes_secret_v1.n8n_ca_bundle[0]'
  terraform import '<module address>.kubernetes_secret_v1.n8n_ca_bundle[0]' '<namespace>/n8n-ca-bundle-secret'
  terraform apply
  ```

## Inbound: `n8n_proxy_hops`

`n8n_proxy_hops` (default `1`, for the module's ALB) sets `N8N_PROXY_HOPS` on
every n8n pod. Count every proxy that adds an `X-Forwarded-For` entry. One
proxy in front of the ALB makes it `2`.

```hcl
module "n8n" {
  # ...
  n8n_proxy_hops    = 2
  alb_inbound_cidrs = ["203.0.113.0/24"] # the proxy's egress addresses
}
```

- Too low, and n8n reports the proxy's IP as the client.
- Too high, and a caller can forge its `X-Forwarded-For` address.
- At any value, a caller that bypasses the proxy can set its own
  `X-Forwarded-For`. That includes a pod that calls the n8n Services
  directly. Restrict the ALB to the proxy's egress addresses with
  `alb_inbound_cidrs` or `alb_inbound_prefix_list_ids`.
- The ALB presents the ACM certificate for `n8n_domain`. If the proxy
  validates the origin against a private CA, pass a `certificate_arn` issued
  by that CA.
- The proxy must pass WebSocket upgrades and forward the original `Host` and
  `Origin` headers, or the editor loses its connection. Set the proxy's idle
  timeout above n8n's server ping interval.

See [ingress.md](./ingress.md#proxy-hops) for the hop count on other paths.

## Both

Set `n8n_extra_ca_pem`, the proxy variables in `n8n_extra_env`, and
`n8n_proxy_hops`. Every example exposes the three as variables.
