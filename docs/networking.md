# Networking

Two optional settings for the cluster network: NetworkPolicy enforcement and
pod DNS.

## NetworkPolicy enforcement

By default EKS does not enforce `NetworkPolicy` objects. Set
`eks_network_policy_enabled = true` to turn on the VPC CNI's enforcement.

```hcl
module "n8n" {
  # ...
  eks_network_policy_enabled = true
}
```

It needs `create_eks = true` and `kubernetes_version` 1.27 or later. The
module then manages vpc-cni as an EKS add-on with
`enableNetworkPolicy = "true"`.

Before you turn it on:

- **The module creates no policies.** Write your own. Enforcement applies to
  every `NetworkPolicy` in the cluster, not only the n8n namespace, so review
  existing policies first.
- **It resets vpc-cni settings.** Hand-edited `aws-node` settings, such as
  `WARM_IP_TARGET`, are replaced with the add-on's defaults. The module
  exposes no other vpc-cni settings. If you need them, leave this input
  `false` and manage the add-on yourself with `enableNetworkPolicy = "true"`
  in its `configuration_values`. `examples/large` manages the add-on this way
  for its own tuning, without enforcement turned on. Do not do both:
  AWS rejects a second resource for the same add-on.
- **Setting it back to `false` does not turn enforcement off.** EKS stops
  managing vpc-cni but leaves it running as configured. To turn enforcement
  off, follow
  [AWS's procedure](https://docs.aws.amazon.com/eks/latest/userguide/network-policy-disable.html):
  delete every `NetworkPolicy`, then set `--enable-network-policy=false` on
  the `aws-network-policy-agent` container.
- **It has no effect on a cluster you bring.** With `create_eks = false` the
  input is ignored and the plan warns. Ask whoever manages that cluster's
  vpc-cni.

AWS's [network policy guide](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy.html)
lists the limits, such as Linux EC2 nodes only. Its
[configuration page](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy-configure.html)
lists the version and kernel (5.10 or later) requirements.

## Pod DNS (`ndots`)

`n8n_dns_config` sets `dnsConfig` on the main, worker and webhook processor
pods. It defaults to `null`, which changes nothing.

Set `ndots:1` on a large or busy deployment:

```hcl
module "n8n" {
  # ...
  n8n_dns_config = {
    options = [{ name = "ndots", value = "1" }]
  }
}
```

Kubernetes gives every pod `ndots:5` and four search domains. A hostname
with fewer than five dots is tried against each search domain before it is
tried as written, so one lookup costs five DNS queries. This affects S3
endpoints (`<bucket>.s3.<region>.amazonaws.com`) and in-cluster Services
(`<svc>.<ns>.svc.cluster.local`). RDS and ElastiCache endpoints have five or
more dots and are not affected.

At high request rates the extra queries can saturate CoreDNS. n8n then fails
executions with `getaddrinfo EAI_AGAIN`. In a load test at about 670
requests per second, `ndots:1` cut DNS queries by 80% and removed the failed
requests.

With `ndots:1`, single-label names still use the search path. The module
addresses its own dependencies by full name. If your configuration refers to
a Service by a short name such as `pgbouncer`, write it as
`pgbouncer.<namespace>.svc.cluster.local` first.

Scaling CoreDNS or running NodeLocal DNSCache also helps at this scale, but
neither removes the extra queries.
