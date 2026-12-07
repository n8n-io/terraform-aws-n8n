# Version currency policy

This module pins a lot of versions: the n8n chart and image, four controller
charts, five Terraform providers, the Terraform CLI floor, `kubernetes_version`,
two database engines, and the CI toolchain that gates every PR. Each pin was
deliberate at the time it was set, and each one can go stale the moment
upstream ships a new release. This doc is the inventory of every pin, where it
lives, and the bump policy for keeping it current on a cadence instead of
waiting for a user to report a version nobody re-checked.

## Inventory

| Pin | Lives in | Tier |
| --- | --- | --- |
| `aws` provider constraint | `versions.tf`/`providers.tf` (root, `modules/controllers`, every `examples/*`; `examples/cloudflare` and `examples/godaddy` declare it in `providers.tf`, the rest in `versions.tf`) | Patch-safe |
| `kubernetes` provider constraint | same 12 files | Verification-required |
| `helm` provider constraint | same 12 files | Verification-required |
| `random` provider constraint | `versions.tf` (root, `examples/large`) | Patch-safe |
| `time` provider constraint | `versions.tf` (root only) | Patch-safe |
| `required_version` (Terraform CLI floor) | 13 `versions.tf`/`providers.tf` files: root, `modules/controllers`, and every `examples/*` | Verification-required. Must stay equal to `TF_FLOOR_VERSION` (below) |
| `n8n_chart_version` default | `variables.tf` | Minor-required for same-major bumps, opened weekly by a workflow (see [Weekly n8n chart bump](#weekly-n8n-chart-bump)); a chart major (e.g. `1.x` to `2.x`) is Verification-required — see [Chart 2.0 upgrade requirements](#chart-20-upgrade-requirements) |
| `lbc_chart_version`, `cluster_autoscaler_chart_version`, `metrics_server_chart_version`, `keda_chart_version` defaults | `variables.tf` | Minor-required |
| `kubernetes_version` default | `variables.tf`, and independently in `examples/customer-managed-cluster` and `examples/customer-managed-everything` | Verification-required (stays `1.35`; see below for why `1.36` isn't a currency gap) |
| `db_engine_version` default | `variables.tf` | Minor-required |
| `customer_managed_db_engine_version` default | `examples/customer-managed-everything/variables.tf` | Minor-required (follows the root default) |
| `aurora_engine_version` local | `examples/large/aurora.tf` | Verification-required (Aurora's supported-version list is not the same list as RDS instance Postgres; confirmed current at `18.4`, see below) |
| Redis engine version (`redis.tf`, hardcoded `"7.1"`) | `redis.tf` | Verification-required (`7.1` is the ceiling for Redis OSS on ElastiCache; anything newer is Valkey-only, a different engine family, out of scope for a version-currency pass) |
| EKS add-on versions (Pod Identity Agent, EBS CSI, and vpc-cni when `eks_network_policy_enabled = true`) | `eks.tf`, `modules/controllers/storage.tf` | Not pinned at all: `aws_eks_addon` omits `addon_version`, so AWS selects its default version for the cluster's Kubernetes version when the add-on is created. Terraform does not upgrade it on later applies. This is a deliberate design choice, not an oversight, and there is nothing to bump |
| `TF_VERSION`, `TFLINT_VERSION`, `CHECKOV_VERSION` | `.github/workflows/terraform-tests.yml` | Verification-required (`CHECKOV_VERSION` doubles as the pin `tests/scripts/check-checkov.sh` enforces locally) |
| `TF_FLOOR_VERSION` (`test-floor` job) | `.github/workflows/terraform-tests.yml` | Not bumped on its own: always `X.Y.0` for a `required_version = ">= X.Y"` floor, the lowest release the floor admits. Moves only when the floor moves, in the same commit. `tests/scripts/check-terraform-floor.sh` (`task terraform-floor`) fails CI if the two disagree. `check-version-drift.sh` does not report it, because it is not meant to track the latest Terraform |
| `MARKDOWNLINT_VERSION` (markdownlint job) | `.github/workflows/terraform-tests.yml` | Patch-safe, but keep in step with the `brew install markdownlint-cli` default contributors use locally, for the same reason as `TERRAFORM_DOCS_VERSION` |
| `TERRAFORM_DOCS_VERSION` (docs job) | `.github/workflows/terraform-tests.yml` | Patch-safe, but keep in step with the `brew install terraform-docs` default contributors use locally (see `AGENTS.md`) |
| Helm CLI version (the `azure/setup-helm` `version` input, `chart`, `chart-coverage` and `webhook-routes` jobs) | `.github/workflows/terraform-tests.yml` | Patch-safe. Keep all three jobs on the same version; `check-version-drift.sh` reports an `ERROR` when they differ |
| `docs/helm-chart-coverage.md`'s declared chart version | `docs/helm-chart-coverage.md` | Must equal `n8n_chart_version`'s default; CI-gated by `tests/scripts/check-helm-chart-coverage.sh` |

## Bump tiers

**Patch-safe.** A newer patch/minor release with no known breaking change and
no plan-time diff for existing deployments. Bump in the same PR as any other
change, or standalone with a one-line CHANGELOG entry. No re-verification
beyond the normal `terraform test`/`tflint`/`checkov` loop.

**Minor-required.** Moves a default that changes what `terraform apply`
deploys. A caller that never set the corresponding variable in their own
`module` block is not shielded by that omission: Terraform resolves the
variable to the module's new default on that caller's very next apply, with
no config change of their own. For a chart version that means an in-place
`helm upgrade` that rolls the release's pods. For `db_engine_version` it
does not move the running instance: `aws_db_instance.n8n` ignores changes to
`engine_version` (`auto_minor_version_upgrade` owns the live minor), so only
a fresh database and the opt-in parameter group's `family` read it. Only a
caller that explicitly pins the variable in their own configuration is
unaffected either way. This
module is still pre-1.0 either way, and the [stability
contract](../README.md#stability--versioning) treats a changed default as a
minor-version-boundary change regardless. Needs: a CHANGELOG entry under
**Changed** naming the old and new value and stating plainly that unpinned
callers move too, a `docs/helm-chart-coverage.md` re-verification when it's
the n8n chart (see that doc's own instructions; `task chart-diff
CANDIDATE=<version>` prints the `values.yaml` diff that re-verification
starts from), and a passing
`tests/scripts/check-main-chart.sh` when it's a chart this module templates
against. An n8n chart bump also moves the default n8n version, so it needs a
passing `tests/scripts/check-webhook-routes.sh` (`task webhook-routes`): if
the new n8n registers a production webhook route that
`local.n8n_webhook_path_prefixes` does not cover, add the entry in the same
pull request. For a controller chart, also compare the new `appVersion`'s
supported Kubernetes range against every `kubernetes_version` this module
accepts, not only the default: metrics-server chart `3.14.0` moved the
floor from `1.31` to `1.34` in a chart minor, which the CHANGELOG has to
say and the variable description has to carry.

**Verification-required.** A provider major, the Terraform CLI floor,
`kubernetes_version`, or an n8n chart major (e.g. `1.x` to `2.x`). These carry
real breaking-change risk (see the Kubernetes provider 3.0 entry in
`README.md`'s Compatibility section for a worked example) and are
release-sized work in their own right, matching this project's past provider
bumps (see `CHANGELOG.md`'s `v0.2.0` entry). A chart major needs the same
rigor as a provider major plus the chart-specific steps the Minor-required
tier lists (re-verification of `docs/helm-chart-coverage.md`, a passing
`tests/scripts/check-main-chart.sh`): read the chart's own `UPGRADING.md` and
architecture decision records in full, not only its `values.yaml` diff, since
a chart major can restructure how values reach the container (as chart 2.0's
move from per-container `extraEnv` lists to `env.<component>` maps did; see
[Chart 2.0 upgrade requirements](#chart-20-upgrade-requirements) below) in
ways a values-yaml diff alone does not surface. Before a numbered chart
release exists, `N8N_CHART_DIR=<local checkout>` lets
`tests/scripts/check-main-chart.sh` and
`tests/scripts/check-helm-chart-coverage.sh` verify against a chart branch
instead of a published version; see each script's header and
`docs/helm-chart-coverage.md`'s own instructions.
Needs, at
minimum: the upstream release's own upgrade guide read in full, a plan-time
diff against every affected resource, an updated `README.md` Compatibility
entry with an upgrade note, and a CHANGELOG entry. A resource-type rename this
provider bump exposes (e.g. an unversioned-to-`_v1` Kubernetes resource) is
**not** bumped reflexively: check first whether the provider supports a
`moved` block across that specific rename (it does not, as of Kubernetes
provider 3.2.1, for the unversioned-to-`_v1` family: see
`terraform-provider-kubernetes` issue #2812). Without one, renaming the
resource type in source forces every existing deployment to destroy and
recreate whatever the module already manages under that address (a namespace,
in this module's case, taking everything inside it down too), which is worse
than living with the provider's deprecation warning until it ships that
support.

## Weekly n8n chart bump

`.github/workflows/bump-chart-version.yml` runs every Thursday, the morning
after the chart's Wednesday release. It finds the newest numbered chart in
the major `n8n_chart_version` is on, reading the `ghcr.io` registry Helm pulls
from, and, if the module is behind, runs `scripts/bump-chart-version.sh` and
opens or updates one pull request from `automated/bump-n8n-chart`. It never
crosses a chart major, never moves backwards, and never merges.

The script carries what this tier asks for: the new default, the
`docs/helm-chart-coverage.md` version line and `image.tag` row, and a
regenerated `README.md`. It writes no CHANGELOG entry: release-please builds
the changelog from the pull request's conventional-commit title. The pull
request body
carries the `values.yaml` diff. CI then runs the checks this tier lists on
the new chart: `check-main-chart.sh`, `check-helm-chart-coverage.sh` and
`check-webhook-routes.sh`. A green bump pull request means those checks
passed with no edits, not that the release is understood. The reviewer still
reads the chart's release notes and checks the diff against the coverage
rows. When a chart change reaches the module, the reviewer adds an upgrade
section here and in `docs/upgrading-n8n.md`, as for the 1.x bumps below.

No allowlist of chart releases needs extending on a bump.
The capacity model in `scaling.tf` used to count task runners on main for any
chart outside a hand-maintained list of verified releases, which made every
bump fail `terraform test` until someone extended the list. It no longer
needs the list. The module always runs queue mode, where n8n 3.x's main never
starts task runners, and where chart 2.x renders the runner container on
workers only (`n8n.mainTaskRunnersEnabled` is `taskRunners.enabled and not
queueMode.enabled`). `check-main-chart.sh` fails if a rendered main or
webhook processor ever carries one.

The workflow pushes and opens the pull request with a GitHub App token
(`RELEASE_APP_ID`, `RELEASE_APP_PRIVATE_KEY`), not `GITHUB_TOKEN`: GitHub
does not run workflows for pushes made with `GITHUB_TOKEN`, so the bump would
never be tested.

## Chart 1.12.0 upgrade requirements

The default moves from `1.11.0` to `1.12.0`, so this belongs in a minor
module release. `n8n_image_tag = null` still delegates to the selected chart,
whose fallback changes from floating `stable` to `appVersion: 2.39.6`.
An existing deployment may already run a newer application. Inspect and pin
its running version before changing the chart; see
[Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1110-to-1120).

Rendering tests cover fallback and explicit image tags, custom repositories,
and worker-only task runners in queue mode. The capacity model removes main
runner requests for upstream `1.12.0`, `1.13.0`, `1.14.0`, `1.15.0` and `1.16.0`, ignoring build metadata
but not prerelease suffixes. That exception has since been removed: see
[Weekly n8n chart bump](#weekly-n8n-chart-bump) for why the model now counts
runners on workers only for every chart. Worker pools still require
their separate preview or verified custom chart.

## Chart 1.13.0 upgrade requirements

The default moves from `1.12.0` to `1.13.0`. `n8n_image_tag = null` still
delegates to the selected chart, whose fallback moves from `appVersion:
2.39.6` to `appVersion: 2.40.5`; inspect and pin the running application
version first if it is not already pinned. See
[Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1120-to-1130).

Upstream stops setting worker (and, where configured, webhook-processor)
`replicas` once an autoscaler owns the count (n8n-io/n8n-hosting#201). This
module's worker deployment always meets that condition, because the module
floors `queueMode.workerReplicaCount` at 1. The first `helm upgrade` to
`1.13.0` therefore removes `spec.replicas` from the worker Deployment, and
Kubernetes defaults it to 1. The target is always 1, not the configured
floor, so for a deployment running more than 1 worker, surplus pods start
terminating and running executions can be interrupted once a pod's
shutdown window ends. On a healthy, unpaused installation, the HPA that KEDA
manages is expected to restore the floor; `keda.worker.pollingInterval`
does not set that HPA's reconciliation interval. This is a release-note item, not a
Terraform input change; see
[Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1120-to-1130) for the
mitigations. This behavior is derived from the chart templates and from how
Helm and Kubernetes handle a removed field. The live validation of this
bump ran at a floor of 1, where the reset is not observable. Webhook
processors are unaffected: their autoscaling is a Terraform-managed HPA in
`scaling.tf`, outside the chart's KEDA/HPA model
(`keda.webhookProcessor.enabled` is never set by this module).
`tests/scripts/check-main-chart.sh` renders the worker Deployment with real
(non-empty) KEDA triggers and asserts `replicas` is omitted, matching this
module's actual shape rather than the chart's bare default.

`n8n_worker_keda_pause` is supported from chart `1.13.0`, not `1.12.0` where
the key first shipped, because `1.12.0` still sets the worker's
`spec.replicas` on every upgrade and would override a held count. The
version floor is a numeric major.minor compare in `scaling.tf`, so it does
not need editing on future bumps.

The new `keda.webhookProcessor.{pause,pausedReplicaCount,pollingInterval,
cooldownPeriod,minReplicaCount,maxReplicaCount,triggers}` values (pausing
webhook processors, including scale-to-zero) are not exposed by this
module. Worker pools still require their separate preview or verified
custom chart; this release carries no worker-pools change either way.

## Chart 1.14.0 upgrade requirements

The default moves from `1.13.0` to `1.14.0`. `n8n_image_tag = null` moves
from `appVersion: 2.40.5` to `appVersion: 2.41.4`; pin first if unpinned. No
Terraform input changes. The chart's removal of
`N8N_AVAILABLE_BINARY_DATA_MODES` does not reach this module's pods, and
1.13.0 → 1.14.0 also renamed the chart's `WEBHOOK_URL` ConfigMap key to
`N8N_WEBHOOK_URL` without a release-note entry (n8n-io/n8n-hosting#184).
The module sends neither deprecated name (except `WEBHOOK_URL` when the
image tags do not prove n8n `2.30.0` or newer) and rejects both in its env
inputs. The upgrade rolls every n8n pod once because the env list changes; see
[Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1130-to-1140).

## Chart 1.15.0 upgrade requirements

The default moves from `1.14.0` to `1.15.0`. `n8n_image_tag = null` moves from
`appVersion: 2.41.4` to `appVersion: 2.42.4`; pin first if unpinned. No
Terraform input changes. Only the chart's helpers, ConfigMap and NOTES
templates changed, plus a new `extraObjects.yaml`; no `deployment-*.yaml`
changed, so queue-mode main pods still carry no task-runner sidecar and the
capacity model's worker-only accounting extends to `1.15.0`.

The one change that reached this module is n8n-io/n8n-hosting#175: the chart
renders `database.ssl.enabled` as `DB_POSTGRESDB_SSL_ENABLED` instead of
`DB_POSTGRESDB_SSL`. The module sets that name through `env.shared`, and
sends `database.ssl.*` only while a CA is delivered, so at the time it
added a chart-version gate that omitted the module's own entry whenever the
pinned chart was known to render `DB_POSTGRESDB_SSL_ENABLED` itself:
unconditionally for any chart major `>= 2`, and for chart `1.x` only on the
upstream repository at a numbered `1.15.0` or newer (`1.x` prereleases were
excluded from that check). Keeping its entry there would have given every
container the name twice. That gate is gone now that `n8n_chart_version`
requires chart major `2` or higher: every accepted chart renders the name
unconditionally, so the module unconditionally omits its own entry whenever
a CA is delivered, with no version check left to drop. A chart that renames
the key again is still caught by `tests/scripts/check-main-chart.sh`, which
checks the shared env ConfigMap's rendered data with and without a CA. The
mocked suites cannot catch it: `helm_release.values` is unknown under plan
mocks.

The same release's upgrade note, that `database.ssl.enabled: true` now actually
negotiates TLS and verifies the certificate, does not affect this module,
which never sets `database.ssl.enabled` without `database.ssl.ca`. See
[Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1140-to-1150).

## Chart 1.16.0 upgrade requirements

The default moves from `1.15.0` to `1.16.0`. `n8n_image_tag = null` moves from
`appVersion: 2.42.4` to `appVersion: 2.43.5`; pin first if unpinned. The
module sends the same Helm values on both charts, so the only differences are
in what the chart itself renders:

- n8n-io/n8n-hosting#228: the chart renders the main `PodDisruptionBudget`
  only while main can run more than one replica, so single-main
  (`n8n_main_hpa_min_replicas = 1`) loses the `minAvailable: 0` budget this
  module still sends; multi-main keeps `minAvailable: 1`. That budget already
  permitted every voluntary eviction, so this changes nothing observable.
  `tests/scripts/check-main-chart.sh` renders both topologies and expects no
  single-main PDB from `1.16.0`; `tests/scripts/smoke-test.sh` accepts either
  shape for single-main.
- n8n-io/n8n-hosting#223: the worker task-runner sidecar gains a liveness
  probe on the launcher's `/healthz`, port 5680. The module sets nothing that
  moves that port; `tests/scripts/check-main-chart.sh` asserts the probe.
- n8n-io/n8n-hosting#229: more than one main now requires
  `multiMain.enabled` and `license.enabled` at render time. Every
  configuration this module accepts already satisfies both.
- The task-runner sidecar moved into a shared `n8n.taskRunnerContainer`
  template helper with the same placement and resources, so `1.16.0` joins
  the capacity model's worker-only accounting above.
- New, not exposed by this module: `editor.url`, `hostAliases`, image
  digests, `persistence.annotations`, per-role `podSecurityContext` and
  `containerSecurityContext`, and `secretRefs.env.N8N_ENCRYPTION_KEY_FILE`.

See [Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1150-to-1160).

## Chart 2.0 upgrade requirements

The default moves from `1.16.0` to `2.0.0`, the first stable chart 2.0
release, published at the existing default `n8n_chart_repository`
(`oci://ghcr.io/n8n-io/n8n-helm-chart`; appVersion `3.4.1`, n8n 3.x). The
pull request first pinned the release candidate `2.0.0-rc.1` (appVersion
`2.44.5`) and moved to `2.0.0` once it was published. This module's
`n8n.tf`/`locals.tf` emit chart-2.0-shaped values (`env.*` maps,
`editor.url`, `webhook.url`; see `docs/helm-chart-coverage.md`).

This is a Verification-required bump, not Minor-required, despite moving
only a chart version: decision `n8n-io/n8n-hosting`
`decisions/0012-env-as-per-component-maps.md` removes
`config.extraEnv`/`queueMode.workerExtraEnv`/`webhook.extraEnv`/
`executions.extraEnv`/`s3.storage.extraEnv`/`secretRefs.env.N8N_HOST`/
`N8N_PORT`/`N8N_PROTOCOL` outright, and chart `2.0.0` also moves n8n to
3.0. The chart's own `UPGRADING.md` was read in full for both `2.0.0-rc.1`
and `2.0.0`, not only a `values.yaml` diff.

`2.0.0-rc.1` to `2.0.0` changed these, each now handled by the module:

- `executions.concurrency.productionLimit`, `serviceAccount.awsRoleArn` and
  `taskRunners.nativePythonRunner` were removed and fail the render. The
  module no longer sends them; `n8n_execution_concurrency_limit` now reaches
  workers as `N8N_CONCURRENCY_PRODUCTION_LIMIT` in `env.worker`, and
  `n8n_task_runner_python_enabled` is deprecated (only `true` is accepted).
- The chart now renders `hpa.webhookProcessor` whenever it is enabled and
  KEDA does not scale webhook processors. The module sends `enabled = false`,
  because `scaling.tf` owns an HPA of the same name.
- The runner sidecar applies the task timeout as well as n8n, and
  `env.shared` does not reach it, so when `n8n_task_runner_timeout` is set the
  module sends `N8N_RUNNERS_TASK_TIMEOUT` in `env.taskRunner` as well as
  `env.shared`. It defaults to `null`, which sends neither, so n8n 3.0's own
  default (60 seconds) applies.
- The chart no longer sets `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS` or
  `N8N_NATIVE_PYTHON_RUNNER`; both move to the module's deprecated-name list.

Verified against the published `2.0.0`:

- `tests/scripts/check-main-chart.sh`, `tests/scripts/check-helm-chart-coverage.sh`
  and `tests/scripts/check-webhook-routes.sh` pass with no override. The
  webhook routes of n8n `3.4.1` match `n8n_webhook_path_prefixes`.
- A values file mirroring the module's default `helm_release.n8n` values
  renders with `helm template` against `2.0.0`, with no unknown keys. The
  chart renders the main HPA and the worker ScaledObject and no
  webhook-processor HPA, so the one from `scaling.tf` is the only one.
- The plan-time suites for the module root and every example.

Verified live on `examples/small` against `2.0.0` (n8n `3.4.1`): a greenfield
install, and an in-place upgrade from the `0.6.0` line (chart `1.16.0`, n8n
`2.43.5`). Both passed the smoke test, with a second plan showing no changes.
The upgrade kept an existing credential decryptable, ran 91 database
migrations without errors, and showed no `CreateContainerConfigError` during
the rollout. A Helm rollback was tested only on `2.0.0-rc.1` with n8n 2.x.
n8n 3.0 changes the database on first start and n8n 2.x cannot run against
it, so a rollback across that boundary needs a database restore; see
[Upgrading n8n](./upgrading-n8n.md#moving-from-chart-1160-to-200).

Verified live again on `examples/small` on 3 December 2026, with
`n8n_helm_atomic` defaulting to `false` and `n8n_task_runner_timeout` to
`null`. The upgrade from `0.6.0` (chart `1.16.0`, n8n `2.43.5`) to `2.0.0`
(n8n `3.4.1`) passed the smoke test, including the Python runner, kept a
credential decryptable, and left no `N8N_RUNNERS_TASK_TIMEOUT` in any
ConfigMap or the runner's environment. Three more checks then ran on
the same stack:

- A failed upgrade (an image tag that does not exist) left the release
  `failed` with nothing rolled back or deleted, and the previous pods kept
  serving. Applying again with the tag fixed upgraded it, but the apply
  ended with `Provider produced inconsistent result after apply` (see
  [Troubleshooting](./troubleshooting.md#terraform-apply-provider-produced-inconsistent-result-after-fixing-a-failed-n8n-upgrade)).
- A failed first install was not saved to state, and the next apply failed
  with `cannot re-use a name that is still in use`
  (hashicorp/terraform-provider-helm#1886). The `helm uninstall` recovery
  in [Troubleshooting](./troubleshooting.md#terraform-apply-failed-first-install-of-n8n-then-cannot-re-use-a-name-that-is-still-in-use)
  worked as written.
- `n8n_pruning_enabled = false` reached the running main pod as
  `EXECUTIONS_DATA_PRUNE=false`.

On 4 December 2026 a second run in us-east-1 rehearsed the rollback from
chart `2.0.0` (n8n 3.x) to `0.6.0` with a database restore, following
[Upgrading n8n](./upgrading-n8n.md#rolling-back). Credentials and workflows
survived and the plan was clean. It also found that the paused worker
ScaledObject keeps `n8n-worker` at 0 replicas until the annotation is
removed, which is now the last rollback step.

**Still open after this pin:**

- The startup license race: on a greenfield install, a webhook processor and
  a worker can each crash once at first start (`Could not activate license`)
  before main has activated the license, then recover.
- Re-running the `examples/medium`/`examples/large` benchmarks. The current
  numbers are from a pre-release chart 2.0 build on n8n 2.x.
- Two `hashicorp/helm` 3.3.0 bugs on the non-atomic path, both with a
  documented workaround and no provider fix yet: a failed first install is
  not saved to state
  ([hashicorp/terraform-provider-helm#1886](https://github.com/hashicorp/terraform-provider-helm/issues/1886);
  [recovery](./troubleshooting.md#terraform-apply-failed-first-install-of-n8n-then-cannot-re-use-a-name-that-is-still-in-use)),
  and fixing forward after a failed upgrade ends with `Provider produced
  inconsistent result after apply` although the upgrade succeeds
  ([what to check](./troubleshooting.md#terraform-apply-provider-produced-inconsistent-result-after-fixing-a-failed-n8n-upgrade)).
- Worker pools: `queueMode.workerGroups` is not in `2.0.0` either. It lives
  only on the chart's separate `preview/worker-pools` branch, which has not
  been rebased onto 2.0, so `n8n_worker_pools` cannot be deployed against any
  published chart yet (see `worker-pools.tf`).

## Controller chart: AWS Load Balancer Controller 3.6.0

`lbc_chart_version` moves from `3.5.0` to `3.6.0` (controller `v3.5.0` to
`v3.6.0`). The chart's `templates/` are identical between the two, so the
module's chart-level wiring (including the misspelled
`webhookConfig.ingressValdationFailurePolicy` it overrides) is unchanged; only
the controller image and the CRDs differ. Helm does not upgrade a chart's
`crds/` directory, so existing clusters keep their current CRDs; the changes
are one optional `TargetGroupBinding` field this module does not use and a
Gateway API description. The chart declares no `kubeVersion`; the module's
default Kubernetes `1.35` was the version exercised. Live behavior re-verified
on `3.6.0` is listed in the `CHANGELOG`; the ALB behaviors documented
elsewhere that were measured on `3.5.0` were not re-measured.

## What this policy deliberately does not force

- **Redis → Valkey.** AWS steers new ElastiCache deployments toward Valkey
  over Redis OSS (see `redis.tf`'s comment on `engine_version`); as of Valkey
  9.0 (May 2026) AWS's own guidance is "use Valkey unless you have a specific
  reason not to," citing lower cost and higher throughput. That is an
  engine-family change, not a version bump: `redis.tf` hardcodes
  `engine = "redis"`, and Valkey is a distinct `engine` value with its own
  version range, not a newer `"7.x"`. It needs its own migration path for
  anyone already running this module's Redis engine (AWS's online migration
  or a blue/green cutover, not a plan-time `engine_version` bump), a docs
  rewrite, and a decision on whether the default changes for new deployments
  or only becomes an option. Tracked as a separate, demand-driven issue
  rather than folded into a version-currency PR.
- **Aurora engine version in `examples/large`.** `aurora_engine_version` is
  independent of the root module's `db_engine_version` (Aurora and RDS
  instance Postgres are different engines with different supported-version
  lists and different release cadences: Aurora typically lags upstream
  PostgreSQL, and this repo's own history shows its exact minor has been
  hand-verified against a live `aws rds describe-db-engine-versions --engine
  aurora-postgresql` call, not inferred from a public announcement).
  Confirmed still current as of this PR: AWS's own August 2026 announcement
  ("Amazon Aurora now supports PostgreSQL 18.4, 17.10, 16.14, 15.18, and
  14.23") lists `18.4` as the newest Aurora PostgreSQL 18 minor, so the
  pinned value is not behind. Re-verify with the live `describe-*` call
  before bumping past it rather than inferring the next minor from a blog
  post; the account/region-scoped API is still the only source that proves
  a specific minor is actually creatable, and public announcements lag or
  stagger regional availability.
- **`kubernetes_version` stays `1.35`, not `1.36`.** EKS made `1.36` generally
  available June 2, 2026 (see AWS's own "what's new" announcement and
  `docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html`), so
  this is not a currency gap in the sense the other rows in this doc mean
  it. It is a gate-compatibility gap instead: the pinned `checkov` 3.3.20
  still hardcodes `CKV_AWS_339`'s allow-list at `["1.29", …, "1.35"]` with
  no `1.36` entry (re-verified against 3.3.20's
  [check source](https://github.com/bridgecrewio/checkov/blob/3.3.20/checkov/terraform/checks/resource/aws/EKSPlatformVersion.py)
  when `CHECKOV_VERSION` moved from 3.3.19 to 3.3.20; the allow-list was
  unchanged between those two releases), so bumping today would
  add a curated-finding suppression for a version this repo's own security
  gate cannot yet vouch for, while `1.35` remains inside AWS's 14-month
  standard-support window. Revisit once a `checkov` release adds `1.36` to
  that list; tracked in
  [#158](https://github.com/n8n-io/terraform-aws-n8n/issues/158).
  `tests/scripts/check-version-drift.sh` reads that allow-list at the pinned
  `CHECKOV_VERSION` and checks it for the next minor above the pin. While
  that minor is missing, the report lists `eks/kubernetes_version` under
  "Known and expected (not actionable)" with its `isEol` flag and a link to
  #158 instead of as drift. It applies the hold only when every input is
  definite, and otherwise reports the line as `DRIFT` or `ERROR`:
  - `isEol: true` (endoflife.date's flag for the end of EKS standard
    support) is `DRIFT` marked `ACTIONABLE` on its own, because a pin
    outside standard support outweighs the checkov gate.
  - The pinned checkov allowing the next minor is `DRIFT` marked
    `ACTIONABLE`.
  - A newer checkov release allowing it is `DRIFT` marked `ACTIONABLE`, to
    bump `CHECKOV_VERSION`, so the fix is visible before anyone makes it.
  - An unreadable or unparseable EKS release list, `isEol` flag, or pinned
    allow-list is an `ERROR` instead, so a network or format failure never
    hides real drift. The one exception is a readable `isEol: true`, which
    is `DRIFT` even when the rest is unreadable (first bullet). The allow-list must be one complete single-line
    list literal; any other shape counts as unparseable. Only the optional
    latest-checkov lookup may fail quietly, since the pinned answer alone
    decides the hold.

## Provider locks and toolchain updates

The provider rows in the drift report compare constraints with upstream
versions, not with the versions selected in `.terraform.lock.hcl`. Check
all 14 tracked lock files: the root, twelve examples, and
`modules/controllers`. A compatible provider update normally changes only
its lock entries, not the module's constraints. Preserve checksums for
`linux_amd64`, `linux_arm64`, and `darwin_arm64`, and leave unrelated
providers unchanged. Consumers of the published module use their own root
lock file, not this repository's locks.

Checkov `3.3.19` adds `CKV_AWS_394`, which requires a `zone-name` or
`zone-id` filter on `aws_availability_zones`. All twelve examples retain
dynamic discovery so they remain runnable across regions without changing
existing subnet placement in a toolchain update. Each data source carries
a scoped exception, not a repository-wide suppression. This accepts a
real risk: `slice(..., 0, 2)` limits the number of zones but does not pin
their identities. Changes to the returned list can replace subnets. For a
long-lived deployment, pin the existing zone identities in the VPC
configuration and review the plan before applying. The published n8n
module itself consumes a pre-existing VPC and performs no zone discovery.

## What the automated drift report cannot see

`tests/scripts/check-version-drift.sh` (run weekly by
`.github/workflows/version-drift.yml`, and on demand via `task
version-drift`) checks every pin reachable from a public API without AWS
credentials: the five Terraform providers (registry.terraform.io, compared
against each constraint rather than a single pinned version: any
comma-separated combination of `~>`, `>=`, `>`, `<=`, `<`, `!=`, `=` or a
bare version over numeric `N[.N[.N]]` versions, evaluated by
`tests/scripts/lib/constraints.sh`, so a constraint that already admits the
latest release reports `OK`, not drift; a prerelease or build-metadata
version, in a constraint or as the latest release, is an explicit `ERROR`,
and Terraform's rule that an exact constraint cannot be combined with
another is not enforced, since Terraform validates `versions.tf` itself),
the CI toolchain (GitHub releases, including
`markdownlint-cli`), the four controller charts this module installs (their
own chart repositories' `index.yaml`), the n8n chart (its own
`oci://ghcr.io/n8n-io/n8n-helm-chart` registry's anonymous tag list, via a
short-lived unauthenticated token and the Docker Distribution `tags/list`
API, filtered to plain `X.Y.Z` release tags; a paginated response is an
`ERROR`, since a truncated list could hide the newest release. ghcr.io does
expose a public, unauthenticated tag index, and an earlier version of this doc and the script
itself claimed otherwise and read `n8n-io/n8n-hosting`'s latest Git tag
instead, which can also exist before the chart is actually published to
GHCR), and `kubernetes_version` against EKS's supported-version list via
`endoflife.date`'s public JSON API (an aggregator over AWS's own
release-calendar docs; AWS itself does not publish this behind an API),
cross-checked against checkov's `CKV_AWS_339` allow-list (see the
`kubernetes_version` entry above).

Each pin is classified `DRIFT` (behind upstream, or a provider constraint
that no longer admits the latest release), `OK` (current, or a constraint
that already admits the latest release), or `ERROR` (the upstream lookup
failed, or this script cannot evaluate the pin's form, e.g. a provider
constraint with an operator or a prerelease version that
`tests/scripts/lib/constraints.sh` does not understand, or a latest provider
release that is not a plain `X.Y.Z` version; these are reported explicitly
rather than silently treated as current), closing with a one-line summary
count of pins behind upstream and errors (an error is a failed lookup or a pin
the script cannot evaluate, so it is not strictly a lookup-failure count). The
`kubernetes_version` hold tracked in #158 is the one pin without a
classification: it is not actionable, so it is listed separately under "Known
and expected". The script exits 0 even when a lookup fails (it still exits 1 if
`curl`, `jq` or `python3` is missing):
`.github/workflows/version-drift.yml`'s only consumer of this output is an
unguarded step with no `if: always()` that syncs it to a single tracking
issue, and a non-zero exit here would make GitHub Actions skip that step
entirely, silently stopping the tracking issue from ever reflecting a run
that hit a lookup failure. Every `ERROR` is already visible in the synced
report text, so a report, not a gate, is still the right contract here;
revisit if that workflow step ever gains `if: always()`. One lookup does not
report an `ERROR` when it fails: the optional lookup of the latest checkov
release behind the #158 hold. The pinned checkov's `CKV_AWS_339` is what holds
`kubernetes_version`, so the line stays under "Known and expected" and only
that run's early warning, that a newer checkov release allows the next minor,
is skipped.

Even the EKS check only proves a version exists and its support window,
not that it is creatable in one specific account and region right now;
only `aws eks describe-cluster-versions`, run with credentials this repo's
CI does not hold (see `AGENTS.md`: never apply from CI, no AWS secrets
configured for any job here), answers that.

It cannot see, and does not attempt to check, two things with no
comparable public aggregator at the minor-version granularity that
matters here:

- **RDS PostgreSQL and ElastiCache Redis supported engine versions.**
  AWS's release-notes pages and "what's new" posts are a reliable public
  signal (this doc's `db_engine_version` and Redis entries above cite
  them), but the account/region-scoped confirmation is
  `aws rds describe-db-engine-versions` /
  `aws elasticache describe-cache-engine-versions`, which need credentials
  this repo does not carry in CI.
- **Aurora's own PostgreSQL version list**, for the same reason, and
  doubly so given it does not track RDS instance Postgres's list (see
  above; this doc's `aurora_engine_version` entry above was confirmed via
  AWS's public announcement, not the live API).

These two still need a human with AWS credentials to run the `describe-*`
call against your own account and region before an account-specific bump
(a live cluster/instance create, not "does this version exist anywhere"),
on the same cadence as the automated report. Between reports, the public
announcement pages are good enough to catch the case this doc's own
history shows actually bites: a config pointing at a minor that has not
released at all yet. Record the result the way `examples/large/aurora.tf`'s
comments already do: the exact command (or announcement) checked, not a
paraphrase.

## Cadence

Review the weekly drift report every time it lands. A patch-safe pin behind
latest: bump it in the next PR that touches that file anyway, no separate
ticket needed. A minor- or verification-required pin behind latest: file an
issue using this doc's tiers to scope the work, the same way issue #124 scoped
this one.
