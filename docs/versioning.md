# Version currency policy

For contributors. This page lists every version the module pins, where each
pin lives, and what a bump needs.

## Inventory

| Pin | Lives in | Tier |
| --- | --- | --- |
| `aws` provider constraint | `versions.tf` or `providers.tf` in the root, `modules/controllers` and every example | Patch-safe |
| `kubernetes` and `helm` provider constraints | Same files | Verification-required |
| `random` provider constraint | `versions.tf` (root, `examples/large`) | Patch-safe |
| `time` provider constraint | `versions.tf` (root) | Patch-safe |
| `required_version` (Terraform floor) | Root, `modules/controllers` and every example | Verification-required. Must equal `TF_FLOOR_VERSION`. |
| `n8n_chart_version` default | `variables.tf` | Minor-required within a chart major. A chart major is Verification-required. |
| `lbc_chart_version`, `cluster_autoscaler_chart_version`, `metrics_server_chart_version`, `keda_chart_version` defaults | `variables.tf` | Minor-required |
| `kubernetes_version` default | `variables.tf`, and separately in `examples/customer-managed-cluster` and `examples/customer-managed-everything` | Verification-required. Held at `1.35`; see [Holds](#holds). |
| `db_engine_version` default | `variables.tf` | Minor-required |
| `customer_managed_db_engine_version` default | `examples/customer-managed-everything/variables.tf` | Minor-required. Follows the root default. |
| `aurora_engine_version` | `examples/large/aurora.tf` | Verification-required. Aurora has its own supported-version list. |
| Redis engine version (`7.1`) | `redis.tf` | Verification-required. `7.1` is the newest Redis OSS on ElastiCache; see [Holds](#holds). |
| EKS add-on versions | Not pinned | Nothing to bump. AWS picks the default for the cluster's Kubernetes version when the add-on is created, and Terraform does not upgrade it later. |
| `TF_VERSION`, `TFLINT_VERSION`, `CHECKOV_VERSION` | `.github/workflows/terraform-tests.yml` | Verification-required. `tests/scripts/check-checkov.sh` enforces `CHECKOV_VERSION` locally too. |
| `TF_FLOOR_VERSION` | `.github/workflows/terraform-tests.yml` | Moves only with the Terraform floor, in the same commit. Always `X.Y.0` for a `>= X.Y` floor. `task terraform-floor` fails if they disagree. |
| `MARKDOWNLINT_VERSION`, `TERRAFORM_DOCS_VERSION` | `.github/workflows/terraform-tests.yml` | Patch-safe. Keep in step with what `brew install` gives contributors. |
| Helm CLI version (`azure/setup-helm`) | `.github/workflows/terraform-tests.yml` | Patch-safe. Keep every job on the same version. |
| Chart version in `docs/helm-chart-coverage.md` | `docs/helm-chart-coverage.md` | Must equal the `n8n_chart_version` default. `task chart-coverage` fails otherwise. |

## Bump tiers

### Patch-safe

A newer release with no known breaking change and no plan diff for existing
deployments. Bump it in any PR, or on its own as a `fix`. The normal test and
lint loop is enough.

### Minor-required

The bump moves a default that changes what `terraform apply` deploys. A caller
who never set the input gets the new default on their next apply. For a chart
version that is an in-place `helm upgrade` that rolls the pods.
`db_engine_version` is the exception: the running instance ignores it, so it
only affects a new database and the opt-in parameter group's `family`.

A minor-required bump needs:

- A `feat` PR title, so it lands in a minor release, and a release note that
  names the old and new value and says callers who did not pin the input move
  too.
- For the n8n chart:
  - Diff `values.yaml` with `task chart-diff CANDIDATE=<version>` and
    re-verify [`docs/helm-chart-coverage.md`](./helm-chart-coverage.md).
  - `tests/scripts/check-main-chart.sh` and
    `tests/scripts/check-helm-render.sh` pass.
  - `tests/scripts/check-webhook-routes.sh` passes. If the new n8n registers a
    webhook route the module's prefix list does not cover, add it in the same
    PR.
- For a controller chart: compare the new version's supported Kubernetes range
  with every `kubernetes_version` the module accepts, not only the default.
  Put any new minimum in the release note and the input's description.

### Verification-required

A provider major, the Terraform floor, `kubernetes_version`, an n8n chart
major, or a CI gate such as checkov. Treat each as a release-sized change. It
needs:

- The upstream upgrade guide, read in full. For a chart major, also read the
  chart's `UPGRADING.md` and decision records. A `values.yaml` diff does not
  show a change in how values reach the container.
- A plan diff for every affected resource.
- The steps a minor-required chart bump needs, when it is a chart.
- An updated compatibility table in `README.md`, upgrade steps in
  `UPGRADING.md`, and a release note.

Before a chart release is published, set `N8N_CHART_DIR=<local checkout>` to
run `check-main-chart.sh` and `check-helm-chart-coverage.sh` against a chart
branch.

Do not rename a resource type because a provider deprecates it, such as an
unversioned Kubernetes resource to its `_v1` name, unless the provider supports
a `moved` block across that rename. Without one, every existing deployment
destroys and recreates the resource. For the namespace that takes everything
in it down. Kubernetes provider 3.2.1 does not support it
([terraform-provider-kubernetes#2812](https://github.com/hashicorp/terraform-provider-kubernetes/issues/2812)).

## Holds

Pins that are behind on purpose.

- **`kubernetes_version` stays `1.35`.** EKS offers `1.36`, but the pinned
  checkov's `CKV_AWS_339` allow-list stops at `1.35`. Bump once a checkov
  release adds `1.36`. Tracked in
  [#158](https://github.com/n8n-io/terraform-aws-n8n/issues/158). The drift
  report lists this pin under "Known and expected" while the hold applies. It
  reports `DRIFT` instead when `1.35` leaves EKS standard support, or when the
  pinned or a newer checkov allows the next minor.
- **Redis stays on Redis OSS `7.1`.** Anything newer on ElastiCache is Valkey,
  a different `engine`. Moving to it is a migration for existing deployments,
  not a version bump, and needs its own issue.
- **`aurora_engine_version` in `examples/large`** does not follow
  `db_engine_version`. Check
  `aws rds describe-db-engine-versions --engine aurora-postgresql` in a real
  account before you bump it.

## Open items on chart 2.0

- On a new install, a webhook processor and a worker can each crash once with
  `Could not activate license` before main has activated the license. They
  recover on restart.
- The `examples/medium` and `examples/large` benchmark numbers are from a
  pre-release chart 2.0 build on n8n 2.x.
- Two `hashicorp/helm` 3.3.0 bugs affect the non-atomic path. Both have a
  workaround in [Troubleshooting](./troubleshooting.md): a failed first
  install is not saved to state
  ([hashicorp/terraform-provider-helm#1886](https://github.com/hashicorp/terraform-provider-helm/issues/1886)),
  and fixing forward after a failed upgrade ends with `Provider produced
  inconsistent result after apply` although the upgrade succeeds.
- Worker pools: `queueMode.workerGroups` is not in chart `2.0.0`. It exists
  only on the chart's `preview/worker-pools` branch, which has no 2.x build,
  so `n8n_worker_pools` cannot be deployed against a published chart yet.

## Provider locks and toolchain updates

- The drift report compares provider constraints with upstream, not the
  versions in `.terraform.lock.hcl`. Check the lock files too: the root,
  `modules/controllers` and every example.
- A compatible provider update normally changes only lock entries. Keep the
  checksums for `linux_amd64`, `linux_arm64` and `darwin_arm64`, and leave
  other providers unchanged.
- Consumers of the published module use their own lock file, not these.
- Every example discovers availability zones dynamically and carries a scoped
  checkov exception for `CKV_AWS_394` on that data source. Keep the exception
  scoped to the data source, not repo-wide. The accepted risk: a change to
  the zones AWS returns can replace subnets. For a long-lived deployment, pin
  the zone identities in the VPC configuration and review the plan.

## What the automated drift report cannot see

`tests/scripts/check-version-drift.sh` (`task version-drift`) runs weekly
through `.github/workflows/version-drift.yml` and syncs its output to one
tracking issue. It needs no AWS credentials. It checks:

- the Terraform providers, against each constraint
- the CI toolchain
- the four controller charts and the n8n chart
- `kubernetes_version`, against EKS's supported versions and checkov's
  allow-list

It reports each pin as `OK`, `DRIFT` or `ERROR`. `ERROR` means a lookup failed
or the script cannot evaluate the pin, such as a prerelease version. The
script exits 0 even then, because it is a report and never a gate.

It does not check:

- **RDS PostgreSQL, ElastiCache and Aurora engine versions.** No public
  source covers them at minor-version detail.
- **Whether a version can be created in a given account and region.** That is
  true for EKS too.

Check those by hand, with AWS credentials, on the same cadence:
`aws rds describe-db-engine-versions`,
`aws elasticache describe-cache-engine-versions` and
`aws eks describe-cluster-versions`.

## Cadence

Read the weekly drift report when it lands.

- A patch-safe pin behind latest: bump it in the next PR that touches the
  file.
- A minor-required or verification-required pin behind latest: file an issue
  and scope it with the tiers above.
