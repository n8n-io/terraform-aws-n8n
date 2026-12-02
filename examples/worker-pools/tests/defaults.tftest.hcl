# Plan-time tests for the worker-pools example using mocked providers.
#
# Exercises the VPC + ACM + module wiring without contacting AWS.
#
# Run: terraform test
#   (from examples/worker-pools/, mocks require terraform >= 1.7)

mock_provider "aws" {
  override_data {
    target = data.aws_availability_zones.available
    values = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}

# Mocked like the providers above, so the module's random and time resources
# need no real provider either.
mock_provider "random" {}
mock_provider "time" {}

variables {
  n8n_domain      = "n8n.test.example.com"
  n8n_license_key = "test-license-key-not-real"
  route53_zone_id = "Z00000000000000000000"

  # Required by this example (see variables.tf). A prerelease, because at the
  # time of writing the only chart that renders queueMode.workerGroups is a
  # preview build of n8n-io/n8n-hosting#189, and the module's precondition on
  # helm_release.n8n takes a prerelease at the caller's word rather than
  # comparing it against a release that does not exist yet. It must also be
  # chart major 2 or higher: the module's automatic prerelease exemption
  # requires it, because a pre-2.0 preview predates the chart 2.0
  # env.shared/env.worker model and would leave n8n unconfigured. No chart 2.x
  # build of preview/worker-pools exists yet (it predates n8n-io/n8n-hosting's
  # #250 env model work), so this version is illustrative only and the
  # example cannot actually be deployed until upstream rebases that branch;
  # see README.md. The module default here would fail every run below for the
  # right reason.
  n8n_chart_version = "2.0.0-preview.workerpools.1"
}

# NOTE on test coverage:
#
# Every run here is `command = plan`, and the plan covers the child module on
# the Route53 path: the variables block above sets a non-null route53_zone_id
# and no certificate_arn. That plans because dns.tf keys its validation records
# off local.acm_domain_names, which is derived from the domain inputs, while the
# record values themselves stay `(known after apply)`, which for_each permits.
# Nothing populates the certificate's computed domain_validation_options, and
# nothing needs to. A run whose plan errors fails the run, so this is real
# coverage rather than a formality.
#
# What that buys is the plan itself plus asserts on this example's own inputs
# and locals. Asserts that need to reach inside the module still belong at the
# repo root in tests/defaults.tftest.hcl, which mocks the lower-level resources
# directly and can see the module's locals.
#
# examples/large/tests/defaults.tftest.hcl takes the opposite approach for its
# own reasons: it pins route53_zone_id to null and supplies a certificate_arn
# stub so it exercises the BYO-cert branch. That is a deliberate choice about
# which branch to cover, not a workaround this file needs.

run "cluster_name_length_validation_rejects_long_names" {
  command = plan

  variables {
    cluster_name = "this-cluster-name-is-definitely-too-long"
  }

  expect_failures = [var.cluster_name]
}

# The custom-image inputs added alongside n8n_image_tag (n8n_image_repository,
# n8n_task_runner_image_tag, n8n_task_runner_image_repository,
# n8n_custom_extensions_path,
# n8n_image_pull_secrets) are intentionally untested here; their variable
# contracts (default, format validation) are covered by
# tests/defaults.tftest.hcl at the repo root, and the passthrough is verified
# manually with a real `terraform plan`.

run "n8n_image_tag_defaults_to_null" {
  command = plan

  assert {
    condition     = var.n8n_image_tag == null
    error_message = "Example must not pin an image tag by default; the module's selected chart default should apply."
  }
}

run "n8n_image_tag_rejects_whitespace" {
  command = plan

  variables {
    n8n_image_tag = " 1.2.3 "
  }

  expect_failures = [var.n8n_image_tag]
}

run "execution_data_storage_mode_rejects_filesystem" {
  command = plan

  variables {
    n8n_execution_data_storage_mode = "filesystem"
  }

  expect_failures = [var.n8n_execution_data_storage_mode]
}

# The pool topology is what this example is for, so it is asserted rather than
# left to the plan alone. local.worker_pools in main.tf is the declaration
# these read; a literal at the module call site would not be reachable here.

run "example_declares_the_three_documented_pools" {
  command = plan

  assert {
    condition     = [for p in local.worker_pools : p.name] == ["heavy", "secteam", "itop"]
    error_message = "The example's pools drifted from the three the README documents: got ${join(", ", [for p in local.worker_pools : p.name])}."
  }

  # Every name has to satisfy the module's own rule, which is tighter than it
  # looks: 1-43 characters, lowercase alphanumerics and hyphens, and both ends
  # alphanumeric, because the chart names the pool's ScaledObject
  # n8n-worker-<name> and KEDA caps that at 54. Asserted here so the example
  # cannot ship a name that plans clean at the example layer and fails the
  # chart's render at apply.
  assert {
    condition = alltrue([
      for p in local.worker_pools :
      can(regex("^[a-z0-9]([a-z0-9-]{0,41}[a-z0-9])?$", p.name))
    ])
    error_message = "An example pool name does not satisfy the module's pool-name rule."
  }

  # verify-worker-pools.sh reads this output to know how many pools to expect
  # on the cluster. Pinned to the literal list rather than to local.worker_pools,
  # which is what outputs.tf already derives it from and would make the compare
  # tautological.
  assert {
    condition     = output.worker_pool_names == ["heavy", "secteam", "itop"]
    error_message = "output.worker_pool_names is ${jsonencode(output.worker_pool_names)}; the live verification script counts against this list, so update it together with the README."
  }

  assert {
    condition     = length(distinct([for p in local.worker_pools : p.name])) == length(local.worker_pools)
    error_message = "The example declares two pools with the same name; each pool is one Deployment and one queue, so they would collide."
  }
}

run "example_keeps_a_scale_to_zero_pool_and_a_resized_pool" {
  command = plan

  # itop exists to show min_replicas = 0 is legal. If it stops being 0 the
  # example silently stops demonstrating scale-to-zero.
  assert {
    condition     = one([for p in local.worker_pools : p.min_replicas if p.name == "itop"]) == 0
    error_message = "The itop pool is the example's scale-to-zero case and must keep min_replicas = 0."
  }

  # heavy is the one pool that overrides sizing; the other two exist to show the
  # fallback to the module-wide worker defaults. Asserted on the values the
  # README's topology table quotes, so the two cannot drift apart silently.
  assert {
    condition     = one([for p in local.worker_pools : p.concurrency if p.name == "heavy"]) == 5
    error_message = "The heavy pool is the example's lower-concurrency case and must keep concurrency = 5, which is the value the README table quotes."
  }

  assert {
    condition     = one([for p in local.worker_pools : p.cpu_request if p.name == "heavy"]) == "1"
    error_message = "The heavy pool is the example's resized case and must keep cpu_request = \"1\"; the node_max arithmetic in main.tf is derived from it."
  }
}

run "example_pool_ceilings_match_the_node_max_arithmetic" {
  command = plan

  # node_max is a literal 8 in main.tf, raised from small's 6 purely to hold
  # these pools at their maxima. node_max is not reachable from here, so this
  # guards the other half: if the pool ceilings grow, the arithmetic behind that
  # 8 no longer holds and the module's capacity check starts warning on the
  # example this repo ships.
  assert {
    condition     = sum([for p in local.worker_pools : p.max_replicas]) == 10
    error_message = "The example's pool maxima changed (now ${sum([for p in local.worker_pools : p.max_replicas])} pods). Re-check node_max against the arithmetic in main.tf before updating this assertion."
  }
}

# The example cannot be applied against the module's default chart, because that
# chart renders no pools. The variable is required rather than defaulted so a
# caller has to choose; this pins that it stays required and stays strict.
run "chart_version_is_required_and_must_be_exact" {
  command = plan

  variables {
    n8n_chart_version = "~> 1.12"
  }

  expect_failures = [var.n8n_chart_version]
}

# A numbered 1.x chart is well-formed SemVer and would otherwise reach the
# module's own precondition on helm_release.n8n, but this example's own
# validation now rejects chart major < 2 outright, same as the module root.
run "chart_version_rejects_a_pre_2_0_chart" {
  command = plan

  variables {
    n8n_chart_version = "1.16.0"
  }

  expect_failures = [var.n8n_chart_version]
}

# No assert on purpose: the coverage is that the plan succeeds. A prerelease
# has to pass both this example's format validation and the module's
# precondition on helm_release.n8n, and a run whose plan errors fails the run.
run "chart_version_accepts_a_prerelease_build" {
  command = plan

  variables {
    n8n_chart_version = "2.0.0-preview.workerpools.3"
  }
}

# ── Data-resource deletion controls ───────────────────────────────────────────
# The worker-pools example passes these through to the module unchanged, the
# same way examples/small does. Verify the wiring by reading the module outputs
# at their defaults and again after setting non-default values.

run "deletion_controls_default_to_module_teardown_friendly_values" {
  command = plan

  assert {
    condition     = module.n8n.rds_deletion_protection == false
    error_message = "db_deletion_protection should pass through as false when the example leaves it at null"
  }

  assert {
    condition     = module.n8n.rds_skip_final_snapshot == true
    error_message = "db_skip_final_snapshot should pass through as true when the example leaves it at null"
  }

  assert {
    condition     = module.n8n.s3_force_destroy == true
    error_message = "s3_force_destroy should pass through as true when the example leaves it at null"
  }

  assert {
    condition     = module.n8n.rds_delete_automated_backups == true
    error_message = "db_delete_automated_backups should pass through as true when the example leaves it at null"
  }

  assert {
    condition     = module.n8n.rds_final_snapshot_identifier == null
    error_message = "db_final_snapshot_identifier should pass through as null when the example leaves it at null"
  }

  assert {
    condition     = module.n8n.rds_backup_retention_period == 7
    error_message = "db_backup_retention_period should pass through as the module's default of 7 when the example leaves it at null"
  }
}

run "deletion_controls_pass_through_to_module" {
  command = plan

  variables {
    db_backup_retention_period   = 14
    db_deletion_protection       = true
    db_skip_final_snapshot       = false
    db_final_snapshot_identifier = "worker-pools-example-final"
    db_delete_automated_backups  = false
    s3_force_destroy             = false
  }

  assert {
    condition     = module.n8n.rds_backup_retention_period == 14
    error_message = "db_backup_retention_period must pass from the example to the module"
  }

  assert {
    condition     = module.n8n.rds_deletion_protection == true
    error_message = "db_deletion_protection must pass from the example to the module"
  }

  assert {
    condition     = module.n8n.rds_skip_final_snapshot == false
    error_message = "db_skip_final_snapshot must pass from the example to the module"
  }

  assert {
    condition     = module.n8n.rds_final_snapshot_identifier == "worker-pools-example-final"
    error_message = "db_final_snapshot_identifier must pass from the example to the module"
  }

  assert {
    condition     = module.n8n.rds_delete_automated_backups == false
    error_message = "db_delete_automated_backups must pass from the example to the module"
  }

  assert {
    condition     = module.n8n.s3_force_destroy == false
    error_message = "s3_force_destroy must pass from the example to the module"
  }
}

# ── AWS Partner Revenue Measurement tag ───────────────────────────────────────
# The example merges the tag into its own tags (VPC, NAT gateway, stand-in
# infrastructure) and passes the same value to the module. Whether the module
# then tags what it creates is asserted in the root tests/defaults.tftest.hcl.
# local.common_tags is built entirely from known inputs, so it is also known
# at plan time and is asserted here directly: deleting the tag merge from this
# example's own main.tf would leave only the variable-contract assertion
# green, so both are checked.

run "aws_partner_attribution_tag_defaults_to_the_product_code" {
  command = plan

  assert {
    condition     = var.aws_partner_attribution_tag == "pc:26au7o6cdeh7fqdt376h9m9xk"
    error_message = "The example must default to the same product code as the module root"
  }

  assert {
    condition     = local.common_tags["aws-apn-id"] == "pc:26au7o6cdeh7fqdt376h9m9xk"
    error_message = "The example must merge the attribution tag into its own common_tags"
  }
}

run "aws_partner_attribution_tag_rejects_a_value_that_is_not_a_product_code" {
  command = plan

  variables {
    aws_partner_attribution_tag = "26au7o6cdeh7fqdt376h9m9xk"
  }

  expect_failures = [var.aws_partner_attribution_tag]
}

run "aws_partner_attribution_tag_rejects_a_value_over_the_aws_tag_value_limit" {
  command = plan

  variables {
    # "pc:" plus 254 characters is 257, one over the 256-character tag value limit.
    aws_partner_attribution_tag = "pc:${join("", [for i in range(254) : "a"])}"
  }

  expect_failures = [var.aws_partner_attribution_tag]
}

# The TLS proxy pass-throughs (n8n_extra_ca_pem, n8n_proxy_hops, n8n_extra_env)
# are intentionally untested here. The module exposes no output that reflects
# them, and helm_release.n8n.values is unknown at plan time under mocks, so a
# run block could only read back the example's own variable. Their contracts
# (defaults, validations, reserved names) are covered by the repo root's
# tests/defaults.tftest.hcl. `terraform validate` checks only that the
# arguments, references and types line up; confirming the rendered result
# needs a real `terraform plan`.
