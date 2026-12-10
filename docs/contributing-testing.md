# Testing and CI

For contributors. This page describes the checks CI runs, how to run them locally, and the limits of the mocked test suites. [`AGENTS.md`](../AGENTS.md) has the rules; this page has the detail behind them.

## Run everything

`task ci` runs the whole loop across the module root and every example. It needs [`task`](https://taskfile.dev). CI doesn't use it, so the raw commands in `AGENTS.md` work the same.

`task ci` leaves out checkov, which needs a pinned install. Run `task checkov` separately.

CI runs `terraform test` twice: on `TF_VERSION`, and on `TF_FLOOR_VERSION`, the lowest Terraform release the module supports. Run the tests on the floor version locally when a change could depend on the Terraform version.

## Test suites

All suites are plan-time tests with mocked providers. They need no AWS credentials.

| File | Covers |
| --- | --- |
| `tests/defaults.tftest.hcl` | The main suite. Add most assertions here. |
| `tests/additional-domains.tftest.hcl` | Runs that need a three-name certificate mock. |
| `tests/main-maintenance.tftest.hcl` | The single-main and multi-main rollout, HPA and disruption settings. |
| `tests/infrastructure-only.tftest.hcl` | `create_kubernetes_resources = false`. The only suite that asserts on the decoded `n8n_helm_values` output. |
| `tests/helm-render.tftest.hcl` | Feeds `check-helm-render.sh`. Not for assertions. |
| `examples/*/tests/defaults.tftest.hcl` | Each example's wiring to the module. |

`mock_provider` is file-scoped, and a mocked value has one shape per file. When a run needs a different mocked shape, put it in its own file. Widening a shared mock weakens every other run that reads it.

The `veksh/godaddy-dns` provider needs credentials even under mocks. Export stubs first:

```bash
export GODADDY_API_KEY=stub GODADDY_API_SECRET=stub
```

## What mocked tests can't show

- **Helm values are unknown at plan.** The values read endpoints that only AWS knows, so a `command = plan` test can't assert on them. `tests/helm-render.tftest.hcl` pins those values with `override_resource`, `override_data` and `override_module` so that `check-helm-render.sh` can render them.
- **`command = apply` fails under mocks.** Mocked ARNs are random strings, and resources that take an ARN reject them. Don't use `apply` to get round plan-time unknowns.
- **Mocks don't enforce ordering.** The mocked `kubernetes` provider creates a namespaced object in a namespace that doesn't exist. A missing dependency edge passes every test and fails on a real apply. When an output is meant to order a caller's resources, return the resource attribute, not the variable.
- **A `run` block can't pass `null` as an argument.** In a `variables` block, `x = null` means unset, so the default applies. In a real `module` block, `null` reaches the module unless the variable sets `nullable = false`. For any input with a default where null means nothing, set `nullable = false`.

When wiring can't be tested under mocks:

1. Assert the variable contract with `command = plan`: default, type, validation.
2. Add a comment in the test file that says why the wiring can't be asserted and how to check it by hand.

## Scripts

Scripts live in `tests/scripts/` unless a path is given. Each has a `task` target with the name shown.

| Script | Task | Checks |
| --- | --- | --- |
| `check-main-chart.sh` | `chart` | Renders the pinned n8n chart for one, two and three mains and checks rollout strategy, HPA bounds and disruption budget. Needs Helm and jq. |
| `check-helm-render.sh` | `helm-render` | Runs `helm template` on the values the module sends to the n8n release. Targets: the module root, `examples/small`, `examples/medium`. Needs Helm and jq. |
| `check-helm-chart-coverage.sh` | `chart-coverage` | Fails when `docs/helm-chart-coverage.md` names the wrong chart version or misses a top-level chart key. Needs Helm. |
| `check-webhook-routes.sh` | `webhook-routes` | Compares the module's webhook path prefixes with the routes n8n registers, read from n8n's source at the pinned version. Needs Helm and curl. |
| `test-check-webhook-routes.sh` | `webhook-routes` | Offline test for the script above. |
| `check-terraform-floor.sh` | `terraform-floor` | Every `required_version` is `>= X.Y` and matches `TF_FLOOR_VERSION`. |
| `check-checkov.sh` | `checkov` | Runs checkov at the pinned `CHECKOV_VERSION`, in two passes. |
| `test-version-drift-constraints.sh` | `drift-constraints` | Offline test for the version constraint evaluator in `lib/constraints.sh`. Needs python3. |
| `check-version-drift.sh` | | Weekly report of pins against upstream. Never gates. See [versioning.md](./versioning.md). |
| `chart-values-diff.sh` | `chart-diff` | Diffs the pinned chart's `values.yaml` against a candidate version. Not in CI. |
| `scripts/check-variable-banners.sh` | `banners` | Every `variable` and `output` sits under a banner comment, in the order the script lists. Not in CI. |
| `scripts/check-example-parity.sh` | `example-parity` | Every example declares the same pass-through variables as `small`, apart from its allowlist. Not in CI. |

Three scripts run against a live deployment and are not in CI: `smoke-test.sh`, `verify-custom-image.sh` and `verify-worker-pools.sh`.

### Helm render

Chart 2.0 has a strict values schema, so a retired or misplaced key fails the apply. `check-helm-render.sh` catches that without an AWS account.

- The module root holds the coverage: one run per group of inputs that changes the shape of the values. When you add a branch to the values map, add its inputs to a run that fits, or add a run.
- The script fails a run whose values are still unknown.
- It can't catch a wrong env var name under `env.*`, or wrong content in `extraVolumes`, `dnsConfig`, `podAnnotations` or KEDA trigger `metadata`. Cover those with plan-time asserts on the locals.

### Webhook routes

Read the exit code:

- `1`: a real mismatch. A route has no prefix, or a prefix covers no route.
- `2`: nothing was compared. `FETCH FAILED` is the network, so run it again. `PARSE FAILED` means n8n changed the shape of its code. Compare by hand, then update the script and its offline test in the same pull request.

The prefix list is a public output. To drop a stale entry, either remove it and say so in the release notes, or keep it and name it in the script's `RETAINED_PREFIXES_DEFAULT`.

### checkov

Findings fail the build. Fix each one, or annotate it at the resource with `checkov:skip=<ID>:<reason>`. `.checkov.yaml` suppresses nothing repo-wide.

checkov skips any resource whose `count` resolves to 0, so an opt-in resource is never checked with defaults. The script therefore runs a second pass with `tests/checkov/opt-in.tfvars`, which turns every opt-in toggle on, and fails if that pass doesn't reach each address in `OPT_IN_RESOURCES`.

- When you add an opt-in `kubernetes_*` resource, add its toggle to the tfvars file and its address to `OPT_IN_RESOURCES`.
- An exported `TF_VAR_*` makes checkov ignore `--var-file`. The script unsets them. If you run checkov directly, unset them yourself.
- checkov has no check for several pod-hardening fields. Give a hand-written pod spec its own `terraform test` assertions for security context, resource limits, image pin and probes.

## Terraform version floor

`required_version` is `>= 1.13` in the module root, `modules/controllers` and all twelve examples. `cloudflare` and `godaddy` declare it in `providers.tf`; the rest use `versions.tf`.

The floor is 1.13 because:

- 1.11 added `override_during`, which the example tests use.
- 1.12 added short-circuit evaluation of `&&` and `||`, which the validations rely on.
- 1.13 fixed a `terraform test` process leak that kills the main suite on a 16 GB runner.

When you raise the floor, change all fourteen declarations and `TF_FLOOR_VERSION` together.

## Condition style

Write guard conditions as a conditional, not with `||`:

```hcl
# Use this.
condition = var.create_database ? (var.db_host == null && var.db_password == null) : true

# Not this.
condition = !var.create_database || (var.db_host == null && var.db_password == null)
```

Both behave the same on supported Terraform versions. The existing blocks use the first form, so match them. Use the same shape for null guards in `validation` blocks: `var.x == null ? true : (...)`.

## Provider lock files

`.terraform.lock.hcl` is committed at the module root and in every example, for `linux_amd64`, `linux_arm64` and `darwin_arm64`. It keys the CI provider cache. Users of the published module never read it.

After you change a `required_providers` constraint, refresh the lock file in that directory:

```bash
terraform providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_arm64
```

On another platform, add it to the command locally and don't commit the result.

## Generated docs and linting

- `terraform-docs .` regenerates the block between `BEGIN_TF_DOCS` and `END_TF_DOCS` in `README.md`. CI runs `terraform-docs --output-check .` at the version in the workflow. A different local version changes table whitespace and fails the check.
- `markdownlint` runs on `README.md`, `CONTRIBUTING.md`, `AGENTS.md`, `UPGRADING.md` and `docs/*.md`, at `MARKDOWNLINT_VERSION`. Rules are in `.markdownlint.jsonc`.
- Fix a lint finding at its cause or in the config file. Use an inline suppression only for a false positive, with a comment that says why.
