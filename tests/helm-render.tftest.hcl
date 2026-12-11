# Renders the module's Helm values, across the inputs that change their shape,
# against the pinned chart.
#
# helm_release.values is unknown under plan mocks because the values map reads
# a few attributes only AWS knows (the database and Redis endpoints). This file
# pins those with override_resource (override_during = plan), which makes
# helm_release.n8n's planned `values` known. tests/scripts/check-helm-render.sh
# runs it with `terraform test -verbose -json`, lifts each run's planned values
# out of the plan, and feeds them to `helm template` against the chart version
# the release names. The runs assert nothing themselves; a plain
# `terraform test` only checks that each one plans.
#
# One run per group of inputs that adds, removes or reshapes keys in
# local.n8n_helm_values (n8n.tf). Inputs that only change a scalar (sizes,
# timeouts, replica counts) are not worth a run: the chart's schema checks
# types, and the defaults already render those keys. When you add a branch to
# the values map, add its inputs to the run whose theme fits, or a new run.
#
# Chart 2.0's values schema is strict (additionalProperties: false), so a
# misspelt, retired or misplaced key anywhere in these runs fails the render,
# and so would the apply.

mock_provider "aws" {
  override_data {
    target = data.aws_caller_identity.current
    values = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/test"
      user_id    = "AIDATESTUSER"
    }
  }

  # n8n_external_secrets_aws_secret_names resolves each name to an ARN.
  mock_data "aws_secretsmanager_secret" {
    defaults = {
      arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:mock-AbCdEf"
    }
  }

  mock_data "aws_secretsmanager_secrets" {
    defaults = {
      arns  = []
      names = []
    }
  }

  # The three endpoints the values map reads. Without these the values stay
  # unknown at plan and there is nothing to render.
  override_resource {
    target          = aws_db_instance.n8n
    override_during = plan
    values          = { address = "n8n-db.example.internal" }
  }

  override_resource {
    target          = aws_elasticache_cluster.n8n
    override_during = plan
    values          = { cache_nodes = [{ address = "n8n-redis.example.internal" }] }
  }

  override_resource {
    target          = aws_elasticache_replication_group.n8n
    override_during = plan
    values          = { primary_endpoint_address = "n8n-redis.example.internal" }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
# The Redis TLS + AUTH run hashes the generated token into a pod annotation
# (checksum/redis-auth-token), so the token must be known at plan.
mock_provider "random" {
  override_resource {
    target          = random_password.redis_auth_token
    override_during = plan
    values          = { result = "not-a-real-redis-auth-token-0123456789" }
  }
}
mock_provider "time" {}

variables {
  aws_region      = "us-east-1"
  cluster_name    = "n8n-cluster"
  n8n_domain      = "n8n.test.example.com"
  vpc_id          = "vpc-test12345"
  private_subnets = ["subnet-priv1", "subnet-priv2", "subnet-priv3"]
  public_subnets  = ["subnet-pub1", "subnet-pub2", "subnet-pub3"]
  vpc_cidr_block  = "10.0.0.0/16"
  certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/test-cert"

  n8n_license_key = "test-license-key-not-real"
}

# Module defaults: multi-main, module-managed RDS, single-node Redis, S3.
run "defaults" {
  command = plan
}

# n8n_main_hpa_min_replicas = 1 is the Business-license path: multiMain off and
# the top-level `strategy` key merged in.
run "single_main" {
  command = plan

  variables {
    n8n_main_hpa_min_replicas = 1
  }
}

# Every credential from a caller-managed Secret, and a caller-managed database
# with its own CA bundle (database.passwordSecret, database.ssl,
# secretRefs.existingSecret and the license.existingSecret block).
run "caller_managed_secrets_and_database" {
  command = plan

  variables {
    n8n_license_key               = null
    n8n_license_key_secret_ref    = { name = "caller-license" }
    n8n_encryption_key_secret_ref = { name = "caller-core-secret" }

    create_database                       = false
    db_host                               = "aurora-cluster.cluster-abc123.us-east-1.rds.amazonaws.com"
    db_password_secret_ref                = { name = "caller-db-secret" }
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIFake\n-----END CERTIFICATE-----\n"
    db_postgresdb_ssl_reject_unauthorized = true
    db_ping_timeout_ms                    = 5000
    db_ping_interval_seconds              = 10
    db_ping_max_failures_before_recovery  = 3
  }
}

# Offline license certificate: rendered through env.shared as a secretKeyRef,
# not the chart's license block.
run "license_certificate" {
  command = plan

  variables {
    n8n_license_key             = null
    n8n_license_cert_secret_ref = { name = "caller-license-cert" }
  }
}

# Module-managed replication group with TLS and AUTH: redis.tls,
# redis.passwordSecret, the KEDA trigger auth metadata and the
# checksum/redis-auth-token pod annotation. Also the optional redis keys.
run "redis_tls_auth_and_queue_settings" {
  command = plan

  variables {
    redis_transit_encryption_enabled  = true
    redis_key_prefix                  = "n8n-prod"
    n8n_redis_timeout_threshold       = 20000
    n8n_queue_worker_lock_duration    = 180000
    n8n_queue_worker_lock_renew_time  = 15000
    n8n_queue_worker_stalled_interval = 45000
  }
}

# Caller-managed Redis with a username and its own AUTH Secret.
run "external_redis" {
  command = plan

  variables {
    create_elasticache          = false
    redis_host                  = "redis.internal.example.com"
    redis_username              = "n8n"
    redis_auth_token_secret_ref = { name = "caller-redis-secret" }
  }
}

# A production concurrency limit lands in env.worker. Mutually exclusive with
# n8n_worker_concurrency, so the two get separate runs. Pruning switched off
# rides along here, with the other execution settings.
run "execution_concurrency_limit" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 20
    n8n_pruning_enabled             = false
  }
}

run "worker_concurrency" {
  command = plan

  variables {
    n8n_worker_concurrency = 20
  }
}

# Task runner image overrides, a custom launcher config, and a task timeout
# (omitted from env.shared and env.taskRunner at its null default).
run "task_runners_customised" {
  command = plan

  variables {
    n8n_task_runners_enabled         = true
    n8n_task_runner_timeout          = 300
    n8n_task_runner_image_repository = "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-runners"
    n8n_task_runner_image_tag        = "3.4.1"
    n8n_task_runner_custom_config    = { config_map_name = "n8n-task-runners-custom" }
  }
}

run "task_runners_disabled" {
  command = plan

  variables {
    n8n_task_runners_enabled = false
  }
}

# Custom image and the pod-level options: image, pull secrets, pod DNS, extra
# volumes, extra env, a custom CA, credential overwrites, community nodes and a
# paused KEDA scaler.
run "custom_image_and_pod_options" {
  command = plan

  variables {
    n8n_image_repository       = "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n"
    n8n_image_tag              = "3.4.1-mypackages"
    n8n_task_runner_image_tag  = "3.4.1"
    n8n_image_pull_secrets     = ["registry-creds"]
    n8n_custom_extensions_path = "/opt/n8n-nodes"
    n8n_dns_config = {
      options = [{ name = "ndots", value = "1" }]
    }
    n8n_extra_volumes = [
      {
        name       = "custom-nodes"
        config_map = { name = "n8n-custom-nodes", default_mode = "0644" }
      },
    ]
    n8n_extra_volume_mounts = [
      { name = "custom-nodes", mount_path = "/opt/n8n-nodes" },
    ]
    n8n_extra_env                        = [{ name = "N8N_HIRING_BANNER_ENABLED", value = "false" }]
    n8n_worker_extra_env                 = [{ name = "MY_WORKER_SETTING", value = "1" }]
    n8n_extra_ca_pem                     = "-----BEGIN CERTIFICATE-----\nMIIFake\n-----END CERTIFICATE-----\n"
    n8n_credentials_overwrite_secret_ref = { name = "n8n-credentials-overwrite" }
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 2
  }
}

# Telemetry and integrations that add env entries and Secret references.
run "observability_and_integrations" {
  command = plan

  variables {
    n8n_metrics_enabled                       = true
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_endpoint           = "http://otel-collector.observability.svc.cluster.local:4318"
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "otel-headers" }
    n8n_log_streaming_managed_by_env          = true
    n8n_log_streaming_destinations_secret_ref = { name = "log-streaming" }
    n8n_external_secrets_update_interval      = 600
    n8n_external_secrets_aws_enabled          = true
    n8n_external_secrets_aws_secret_names     = ["n8n/workflow-vault"]
  }
}

# The literal destinations list renders N8N_LOG_STREAMING_DESTINATIONS as a JSON
# string, a different value shape from the Secret reference above. The two
# inputs are mutually exclusive, so it needs its own run.
run "log_streaming_literal_destinations" {
  command = plan

  variables {
    n8n_log_streaming_managed_by_env = true
    n8n_log_streaming_destinations = [
      { type = "webhook", url = "https://hooks.example.com/n8n" },
    ]
  }
}

# Worker pools need a chart that renders queueMode.workerGroups. No published
# chart does yet, so the script skips this run while the preview chart below is
# missing from the registry (Early Alpha; see examples/worker-pools).
run "worker_pools" {
  command = plan

  variables {
    n8n_chart_version = "2.0.0-preview.workerpools.1"
    node_max          = 20
    db_instance_class = "db.t3.medium"
    n8n_worker_pools = [
      { name = "gpu", min_replicas = 1, max_replicas = 4 },
      { name = "sec-team", min_replicas = 1, max_replicas = 3 },
    ]
  }
}
