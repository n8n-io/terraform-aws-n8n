# terraform-aws-n8n

A Terraform module that deploys n8n on AWS: EKS, RDS PostgreSQL, ElastiCache Redis, S3 and the n8n Helm chart. It is published to the Terraform Registry as `n8n-io/n8n/aws`. This file is for AI agents working in this repository; human contributors should read [CONTRIBUTING.md](CONTRIBUTING.md).

## Layout

- `*.tf` at the root: the module, one file per concern (`eks.tf`, `database.tf`, `redis.tf`, `s3.tf`, `dns.tf`, `n8n.tf` and so on). The module is flat on purpose. Put a resource in the file that matches its concern.
- `modules/controllers/`: the cluster controllers, callable on their own.
- `examples/`: twelve complete configurations. `small` is the baseline. Most of the others are `small` with one difference.
- `docs/`: user guides. Files named `contributing-*.md` and `versioning.md` are for contributors.
- `tests/*.tftest.hcl`: plan-time tests with mocked providers. `tests/scripts/` and `scripts/`: CI checks.
- `README.md`: the entry point. terraform-docs generates the block between `BEGIN_TF_DOCS` and `END_TF_DOCS`. Never edit it by hand.
- `CHANGELOG.md`: written by release-please. `UPGRADING.md`: the upgrade guide, one section per major version.

## Writing

Most of what this repo ships is text that a user reads: the README, `docs/`, example READMEs, variable descriptions and validation messages. The reader is a platform engineer deploying n8n. They have not seen the pull request, the issue or the code.

- **Say what it does and what to do.** Lead with the task. Then the inputs to set, with an example. Then what to watch for.
- **Keep what changes the reader's next action.** Data loss, resource replacement, downtime, cost, a version or license requirement.
- **Leave out how we got here.** No design rationale, rejected alternatives, what the module used to do, issue or PR numbers, source file names or test names. Reasoning goes in the PR description. A comment may explain the code beside it.
- **State the result, not the experiment.** Write "Set `n8n_redis_timeout_threshold = 60000` so pods ride out a failover", not how the failover was tested. One supporting number at most.
- **One topic, one place.** Link to it from everywhere else.
- **The README is an entry point.** A new feature gets a guide in `docs/` and one line under "Guides". It does not get a README section.
- **Variable descriptions are reference text.** What the input does, its constraint, and the one consequence a user must know. Three sentences at most. Anything longer goes in a guide, and the description ends with `See docs/<page>.md.`
- **Validation messages** say what is wrong and how to fix it.
- **Upgrade steps** go in the release notes (see Releases), not in guides. `UPGRADING.md` holds the steps for moving to a new major version.
- **Comments** explain why in a line or two, scoped to the code beside them and not to the change that added them.
- Write plain English for an international audience: short sentences, active voice, one instruction per sentence. Cut "note that", "worth knowing", "simply" and similar filler.

Before you finish, read the text as the user. Cut every sentence that would not change what they do.

Keep this file to rules. Explanations go in [docs/contributing-testing.md](docs/contributing-testing.md).

## Checks

`task ci` runs everything below across the root and every example. The raw commands are:

```bash
export GODADDY_API_KEY=stub GODADDY_API_SECRET=stub   # the GoDaddy provider needs these, even in tests

terraform fmt -recursive
terraform init -backend=false
terraform validate
terraform test
tflint --init && tflint --format compact
terraform-docs --output-check .
markdownlint README.md CONTRIBUTING.md AGENTS.md UPGRADING.md docs/*.md
```

Repeat `init`, `validate`, `test`, `tflint` and `terraform-docs --output-check .` in each example you touched. A change to `modules/controllers` needs `examples/customer-managed-everything`, the only example that calls it directly.

CI also runs the scripts in `tests/scripts/` and checkov. [docs/contributing-testing.md](docs/contributing-testing.md) lists each one and when it matters. Never run `terraform apply` from CI.

## Adding an input

1. Add it to `variables.tf` under the banner for what it configures, with a `description`, a `type`, a default where one makes sense, and a `validation` block where it catches a real mistake. `scripts/check-variable-banners.sh` holds the banner list.
2. Set `nullable = false` when the input has a default and null means nothing.
3. Give a new input a default that leaves existing deployments unchanged.
4. Add an `assert` to `tests/defaults.tftest.hcl`. Use `command = plan`.
5. If the input changes the Helm values, add it to a run in `tests/helm-render.tftest.hcl`.
6. If users of the examples need it, pass it through `examples/small` and the variants. `scripts/check-example-parity.sh` fails when they disagree.
7. Run `terraform-docs .` to regenerate the README. CI fails when it is stale.

## Adding a resource

1. Tag it with `local.common_tags` if it supports tags.
2. Name the main resource of each kind `n8n`. Use `snake_case` everywhere.
3. Fix checkov findings. Annotate one at the resource, with a reason, only when the finding is wrong for this module.
4. An opt-in `kubernetes_*` resource also needs an entry in `tests/checkov/opt-in.tfvars` and in `OPT_IN_RESOURCES` in `tests/scripts/check-checkov.sh`.
5. A hand-written pod spec needs its own test assertions for security context, resource limits, image pin and probes.
6. Mark an output that carries a secret `sensitive = true`.

## Tests

- Mocked tests can't see Helm values, dependency ordering, or a `null` passed by a caller. [docs/contributing-testing.md](docs/contributing-testing.md#what-mocked-tests-cant-show) says what to do in each case.
- Don't use `command = apply` to work round a plan-time unknown.
- Write guard conditions as `guard ? body : true`, not `!guard || body`.
- An output that orders a caller's resources returns the resource attribute, not the input variable.

## Changing a version

Read [docs/versioning.md](docs/versioning.md) before you change any pinned version. `required_version` lives in fourteen places and must match `TF_FLOOR_VERSION` in CI. After changing `required_providers`, [refresh the lock file](docs/contributing-testing.md#provider-lock-files) in that directory.

## Breaking changes

A change is breaking when a deployment that works today needs new inputs or manual steps to upgrade, or when the upgrade replaces a resource that holds data. That includes renaming or removing an input or output, changing a default that replaces or resizes infrastructure, changing a resource address without a `moved` block, and raising a provider or Terraform floor. Mark it `feat!:` and say in the PR description what users must do.

Ask before making a breaking change that the task did not call for.

## Releases

`.github/workflows/release.yml` runs release-please on every push to `main`. It keeps one release PR open with the next version and its `CHANGELOG.md` entry. Merging that PR creates the tag and the GitHub release, and the Terraform Registry picks up the tag.

- **The squash-merge title is the changelog line.** Write it for users. Only `feat`, `fix`, `perf`, `revert`, `docs` and `refactor` titles appear in the changelog and lead to a release. `feat` bumps the minor version, the others the patch, and `feat!:` or a `BREAKING CHANGE:` footer marks a breaking change.
- **Don't edit `CHANGELOG.md` or `.release-please-manifest.json`.** To force a version, add a `Release-As: X.Y.Z` footer to a commit.
- **Custom release notes go on the release PR.** Just before merging, edit both its `CHANGELOG.md` entry and the notes in its PR body, keeping the body's markers. release-please rebuilds both on every merge to `main`.

## This repository is public

- Describe customers generically. Never name one in a commit, branch, PR, example or test.
- On a security fix, say what the code now does, not what it prevents.
- Keep credentials out of commands, examples and `.tfvars` files.

## Don't

- Configure providers inside the module. The caller does that.
- Add a nested `module` call without a strong reason.
- Commit `terraform.tfstate*`, `*.tfplan` or `terraform.tfvars`.
- Silence a lint or checkov rule as a first response. Fix the cause or the config file.
- Hand-edit the files in `.agents/skills/`. They are vendored from hashicorp/agent-skills. Where a skill disagrees with this file, this file wins.
- Push, open a PR or post a comment on someone's behalf before a person has read the text.
