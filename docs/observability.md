# Observability

The module exposes n8n's metrics, traces and log streaming. It does not
install Prometheus, Grafana, an OpenTelemetry collector or a log shipper. Use
your own monitoring stack for those.

## Prometheus metrics

```hcl
module "n8n" {
  # ...

  n8n_metrics_enabled = true
}
```

Main, worker and webhook processor pods then serve metrics at `/metrics` on
port `5678`, the port n8n already listens on. The chart has no `ServiceMonitor`
option and the module has no input for annotations on the n8n pods, so
configure the scrape in your monitoring stack. With the Prometheus Operator,
create a `ServiceMonitor` or `PodMonitor`.

### Queue depth

n8n's own queue metrics are reported per main pod, so they do not give a
reliable queue depth with more than one main. Read the depth from Redis:

```hcl
module "n8n" {
  # ...

  redis_exporter_enabled = true
}
```

This deploys a [`redis_exporter`](https://github.com/oliver006/redis_exporter)
Deployment and a `redis-exporter` Service on port `9121`. It uses the same
Redis endpoint, TLS setting, key prefix and AUTH Secret as n8n. It does not
depend on `n8n_metrics_enabled`.

- The queues that KEDA scales workers on are
  `redis_key_size{key="<prefix>:jobs:wait"}` and
  `redis_key_size{key="<prefix>:jobs:active"}`. Select on the `key` label: the
  exporter adds a `db` label too.
- The standard Redis metrics are exported as well, such as evictions and
  connected clients.
- The pod carries `prometheus.io/scrape` annotations. With the Prometheus
  Operator, point a `ServiceMonitor` at the `redis-exporter` Service.
- With a Redis you run yourself, TLS on, and a CNAME in `redis_host`, the
  exporter's certificate check fails because the certificate names the real
  host. Put the real host name in `redis_host`.

## OpenTelemetry tracing

Deploy a collector yourself, then point n8n at it:

```hcl
module "n8n" {
  # ...

  n8n_otel_enabled                = true
  n8n_otel_exporter_otlp_endpoint = "http://otel-collector.observability.svc.cluster.local:4318"
}
```

Give the collector's base URL. n8n appends `/v1/traces`. The module sets the
`N8N_OTEL_*` variables on main, worker and webhook processor pods, which trace
propagation between them needs.

These optional inputs default to `null`, which leaves n8n's own default in
place:

- `n8n_otel_exporter_otlp_headers`
- `n8n_otel_exporter_service_name`
- `n8n_otel_traces_sample_rate`
- `n8n_otel_traces_include_node_spans`
- `n8n_otel_traces_inject_outbound`
- `n8n_otel_traces_production_only`

`n8n_otel_exporter_otlp_headers` usually carries a collector token. The value
is stored in Terraform state, the Helm release and a ConfigMap in the n8n
namespace. To keep it out of all three, store the header string in a
Kubernetes Secret and reference it instead. Set one or the other, not both:

```hcl
n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = "headers" }
```

See the
[n8n OpenTelemetry docs](https://docs.n8n.io/hosting/logging-monitoring/opentelemetry/)
for what n8n traces.

## Log streaming

Requires an Enterprise license with the log streaming entitlement.

To manage n8n's [log streaming](https://docs.n8n.io/log-streaming/)
destinations from Terraform instead of the UI:

```hcl
module "n8n" {
  # ...

  n8n_log_streaming_managed_by_env = true
  n8n_log_streaming_destinations = [
    {
      type             = "webhook"
      label            = "Audit events"
      enabled          = true
      subscribedEvents = ["n8n.audit", "n8n.workflow"]
      url              = "https://hooks.example.com/n8n"
      method           = "POST"
    },
  ]
}
```

- Each destination has a `type` of `webhook`, `syslog` or `sentry`, plus the
  fields for that type from the
  [n8n docs](https://docs.n8n.io/log-streaming/#configure-using-environment-variables).
- n8n reapplies the destinations on every start and makes the Log Streaming
  settings read-only in the UI.
- Setting `n8n_log_streaming_managed_by_env` back to `false` keeps the last
  applied destinations and makes them editable in the UI again.
- The destinations are stored in plain text in Terraform state, the Helm
  release and a ConfigMap in the n8n namespace. Webhook headers and Sentry
  DSNs often carry credentials, so restrict access to all three.
