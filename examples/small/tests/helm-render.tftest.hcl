# Renders the Helm values this example sends to helm_release.n8n against the
# pinned chart, as a check that a real caller's wiring renders.
# tests/scripts/check-helm-render.sh runs this file with
# `terraform test -verbose -json`, lifts the planned values out of the plan and
# runs `helm template` on them. The run asserts nothing itself; a plain
# `terraform test` only checks that it plans. Coverage of the module's input
# combinations lives in the repo root's tests/helm-render.tftest.hcl.
#
# helm_release.values is unknown under plan mocks unless every computed value
# the values map reads is pinned, which is what the overrides below do:
# - module.vpc: the example's depends_on on the VPC module would otherwise
#   leave a change pending when the module plans, and Terraform then defers
#   every data source inside the module, including the account-ID read the S3
#   bucket name embeds.
# - the database and Redis endpoints, and the module's account ID.
# examples/medium/tests/helm-render.tftest.hcl is identical; keep them in step.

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

variables {
  n8n_domain      = "n8n.test.example.com"
  n8n_license_key = "test-license-key-not-real"
  route53_zone_id = "Z00000000000000000000"
}

run "helm_values_are_planned" {
  command = plan

  override_module {
    target = module.vpc
    outputs = {
      vpc_id          = "vpc-0123456789abcdef0"
      private_subnets = ["subnet-priv1", "subnet-priv2"]
      public_subnets  = ["subnet-pub1", "subnet-pub2"]
      vpc_cidr_block  = "10.0.0.0/16"
    }
  }

  override_resource {
    target          = module.n8n.aws_db_instance.n8n
    override_during = plan
    values          = { address = "n8n-db.example.internal" }
  }

  override_resource {
    target          = module.n8n.aws_elasticache_cluster.n8n
    override_during = plan
    values          = { cache_nodes = [{ address = "n8n-redis.example.internal" }] }
  }

  override_resource {
    target          = module.n8n.aws_elasticache_replication_group.n8n
    override_during = plan
    values          = { primary_endpoint_address = "n8n-redis.example.internal" }
  }

  override_data {
    target          = module.n8n.data.aws_caller_identity.current
    override_during = plan
    values = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/test"
      user_id    = "AIDATESTUSER"
    }
  }
}
