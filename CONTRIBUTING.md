# Contributing

Thanks for considering a contribution to `terraform-aws-n8n`.

## Before you start

- Open an [issue](https://github.com/n8n-io/terraform-aws-n8n/issues)
  for anything non-trivial before opening a PR. Aligning on the
  approach first avoids wasted work on both sides.
- For security findings, **do not** open a public issue. See
  [`SECURITY.md`](./SECURITY.md).
- For general n8n questions (not specific to this module), use the
  [n8n community forum](https://community.n8n.io/) instead.

## Development setup

The deep guide for working in this repo lives in [`AGENTS.md`](./AGENTS.md)
— read it before making changes. It covers the local validation loop,
the test framework, and the quality bar this module is held to.

The short version:

```bash
# Stub credentials so the veksh/godaddy-dns provider initializes during
# `terraform test`. Required once per shell session.
export GODADDY_API_KEY=stub GODADDY_API_SECRET=stub

terraform fmt -recursive
terraform init -backend=false
terraform validate
terraform test -verbose
tflint --init && tflint --format compact
terraform-docs --output-check .
```

Repeat the `init / validate / test / tflint / terraform-docs` block
under each example directory (`examples/small`, `examples/medium`,
`examples/large`, `examples/cloudflare`, `examples/godaddy`,
`examples/split-ingress`, `examples/worker-pools`,
`examples/customer-managed-redis`,
`examples/customer-managed-s3`, `examples/customer-managed-cluster`,
`examples/customer-managed-everything`, `examples/infrastructure-only`),
which mirrors the CI matrix
exactly. CI will run the same matrix on your PR.

Don't skip the `customer-managed-*` four. `customer-managed-everything`
invokes `modules/controllers` directly rather than through the root
module, so it is the only root that catches a change to that submodule's
input contract; a new required variable there validates fine everywhere
else and fails only here.

If you have [`task`](https://taskfile.dev) installed (`brew install
go-task`), `task ci` runs the same fmt/validate/test/lint/docs matrix
across the module root and every example in one command. See
[`Taskfile.yml`](./Taskfile.yml) for the individual targets (`task fmt`,
`task validate`, `task test`, `task lint`, `task docs`,
`task docs-generate`).

## Commit messages

We follow [Conventional Commits](https://www.conventionalcommits.org/):

```text
<type>(<optional scope>): <imperative summary, <72 chars>

<optional body explaining the why>
```

Common types: `feat`, `fix`, `docs`, `refactor`, `test`, `chore`.
Scope is optional but useful (e.g. `feat(database): add Aurora
Multi-AZ option`). Use the imperative mood ("add", not "added" or
"adds").

PRs are squash-merged, and
[release-please](https://github.com/googleapis/release-please) builds
`CHANGELOG.md` from the PR titles, so write the title as the changelog line
you want users to read. Only `feat`, `fix`, `perf`, `revert`, `docs` and
`refactor` titles appear in it and lead to a release. Mark a breaking change
with `!` (`feat!: ...`). A CI check fails a title that isn't a conventional commit. Don't edit `CHANGELOG.md` in your PR; custom release notes are added on the
release PR (see [`AGENTS.md`](./AGENTS.md#releases)).

## Pull requests

- Open PRs against `main`. Don't push directly to `main`; it's
  protected.
- One logical change per PR. Smaller PRs review faster.
- If you add a new input, surface it through a `terraform-docs`
  regeneration (`terraform-docs markdown table --output-file README.md
  --output-mode inject .`) — CI checks that the README is in sync.
- If you add a non-trivial new resource or behavior, add a plan-time
  assertion in `tests/defaults.tftest.hcl` (or the relevant example's
  test suite).
- All CI checks must be green before merge.

See [`AGENTS.md`](./AGENTS.md) for details on adding inputs, adding
resources, and what *not* to change. See
[`docs/customer-managed-infrastructure.md`](./docs/customer-managed-infrastructure.md)
specifically before adding a new `create_<x>`/`install_<x>` toggle for a
customer-managed layer, and [`docs/versioning.md`](./docs/versioning.md)
before bumping any pinned version (a provider, a chart, `kubernetes_version`,
a database engine, or the CI toolchain): it has the full inventory and the
bump tier each one falls into.
