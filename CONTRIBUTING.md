# Contributing

Thanks for considering a contribution to `terraform-aws-n8n`.

## Before you start

- Open an [issue](https://github.com/n8n-io/terraform-aws-n8n/issues) before a pull request for anything non-trivial, so we can agree on the approach first.
- Don't open a public issue for a security finding. See [SECURITY.md](./SECURITY.md).
- For questions about n8n itself, use the [community forum](https://community.n8n.io/).

## Development setup

You need Terraform `>= 1.13`, [tflint](https://github.com/terraform-linters/tflint), [terraform-docs](https://terraform-docs.io/) and [markdownlint-cli](https://github.com/igorshubovych/markdownlint-cli). The tests use mocked providers, so you don't need AWS credentials.

```bash
# The GoDaddy provider needs credentials even in tests. Stubs are enough.
export GODADDY_API_KEY=stub GODADDY_API_SECRET=stub

terraform fmt -recursive
terraform init -backend=false
terraform validate
terraform test
tflint --init && tflint --format compact
terraform-docs --output-check .
markdownlint README.md CONTRIBUTING.md AGENTS.md UPGRADING.md docs/*.md
```

Repeat `init`, `validate`, `test`, `tflint` and `terraform-docs --output-check .` in each example directory you touched.

With [`task`](https://taskfile.dev) installed, `task ci` runs all of this across the module and every example.

More detail:

- [Testing and CI](./docs/contributing-testing.md): every check CI runs and the limits of the mocked tests.
- [Versioning](./docs/versioning.md): read before you change a pinned version.
- [Customer-managed layers](./docs/contributing-customer-managed-layers.md): read before you add a `create_<x>` or `install_<x>` toggle.
- [AGENTS.md](./AGENTS.md): the rules for changes, including how to write docs and variable descriptions. They apply to people as well as agents.

## Pull requests

- Open pull requests against `main`. One logical change in each.
- Write the title as a [Conventional Commit](https://www.conventionalcommits.org/): `feat: ...`, `fix(database): ...`. Pull requests are squash-merged, and [release-please](https://github.com/googleapis/release-please) builds `CHANGELOG.md` from the titles, so write the title as the changelog line you want users to read. A CI check rejects other titles.
- Only `feat`, `fix`, `perf`, `revert`, `docs` and `refactor` appear in the changelog and lead to a release. Mark a breaking change with `!` (`feat!: ...`) and say in the description what users must do.
- Don't edit `CHANGELOG.md`.
- If you add or change an input or output, run `terraform-docs .` and commit the README.
- If you add behavior, add a plan-time assertion to `tests/defaults.tftest.hcl` or the example's test file.
