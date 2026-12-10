# n8n Helm chart value coverage

The module installs the [n8n Helm chart](https://github.com/n8n-io/n8n-hosting/tree/main/charts/n8n) and sets a fixed subset of its values from Terraform inputs. This page lists which chart values the module exposes, which it hardcodes, and which it leaves at the chart default.

The module supports chart 2.x only. The chart's values schema rejects any key it does not know, so a value from another chart version fails the install.

**Verified against chart version `2.0.0`**, the default of `n8n_chart_version` (appVersion `3.4.1`, n8n 3.x).

**There is no raw-values passthrough.** `n8n_extra_env` reaches environment variables only. For a chart key the module does not set, see [Not currently configurable](#not-currently-configurable).

Contributors: when you change the `n8n_chart_version` default, run `task chart-diff CANDIDATE=<new>` to diff the two `values.yaml` files, then update the version line above and any affected rows in the same pull request. `task chart-coverage` fails if the version line disagrees with the default, or if the chart has a top-level key that neither the table nor [Not currently configurable](#not-currently-configurable) mentions in backticks.

## Coverage by chart section

| Chart key(s) | Module coverage |
| --- | --- |
| `image.tag` | `n8n_image_tag` (null = selected chart default; `appVersion: 3.4.1` in `2.0.0`). Pin the running version before a chart upgrade to avoid a downgrade; see [Upgrading n8n](./upgrading-n8n.md) |
| `image.repository` | `n8n_image_repository` (null = chart default) |
| `image.digest` | Not exposed |
| `image.pullPolicy` | Not exposed; chart default used |
| `imagePullSecrets` | Not set. The module attaches `n8n_image_pull_secrets` to its own ServiceAccount instead (see the `serviceAccount.create/name` row) |
| `enableServiceLinks` | Not exposed; chart default (`false`) used |
| `nameOverride`, `fullnameOverride` | Not exposed; chart default (both `""`, deriving names from the release name) used |
| `commonLabels`, `commonAnnotations`, `podLabels` | Not exposed |
| `queueMode.enabled/workerReplicaCount/workerConcurrency` | Hardcoded `true` / `max(1, n8n_worker_keda_min_replicas)` / `n8n_worker_concurrency` (default `null`, sent only when set). The KEDA floor, `keda.worker.minReplicaCount`, keeps the raw value, including `0`. Setting `n8n_worker_concurrency` together with an `n8n_execution_concurrency_limit` other than `-1` fails the plan, because the chart rejects a worker that has both |
| `queueMode.workerGroups` | `n8n_worker_pools` (**Early Alpha, subject to change without notice**), one group per pool. A pool's CPU and memory fall back to the `n8n_worker_*` values and its `concurrency` to `n8n_worker_concurrency`. Its `min_replicas`/`max_replicas` default to `1`/`5`. **Not in chart `2.0.0`**: the key exists only on the chart's `preview/worker-pools` branch, which has no 2.x build yet. The plan fails for any `n8n_chart_version` unless `n8n_worker_pools_chart_verified` is set. Only a prerelease tag starting with `preview.` is exempt, so `-rc.N`, `-beta.N` and `-alpha.N` builds need it too |
| `webhookProcessor.enabled/replicaCount/disableProductionWebhooksOnMainProcess` | Hardcoded `true` / `n8n_webhook_hpa_min_replicas` / hardcoded `true` |
| `multiMain.enabled/replicas/antiAffinity.type`, top-level `replicaCount` | `n8n_main_hpa_min_replicas > 1` / `n8n_main_hpa_min_replicas` / hardcoded `"preferred"` / `n8n_main_hpa_min_replicas`. Single-main mode uses the top-level `replicaCount` |
| `multiMain.topologySpreadConstraints`, `multiMain.setup.keyTtl/checkInterval` | Not exposed; chart default used |
| `taskRunners.enabled/launcher.autoShutdownTimeout/resources` | `n8n_task_runners_enabled` / `n8n_task_runner_auto_shutdown_timeout` / `n8n_task_runner_*_request`/`*_limit`. The runner image decides whether Python runs, so `n8n_task_runner_python_enabled` is deprecated and only `true` is accepted. Task runners run on workers only |
| `taskRunners.image.tag` | `n8n_task_runner_image_tag` (null = application image tag) |
| `taskRunners.image.repository` | `n8n_task_runner_image_repository` (null = chart default `n8nio/runners`) |
| `taskRunners.image.digest` | Not exposed |
| `taskRunners.mode` | Not exposed; chart default used |
| `taskRunners.broker.port` | Hardcoded `5679` |
| `taskRunners.authToken.{existingSecret,existingSecretKey}` | The module-created Secret `n8n-task-runner-token` (key `N8N_RUNNERS_AUTH_TOKEN`), holding a token the module generates |
| `taskRunners.customConfig` | `n8n_task_runner_custom_config` (null = image's baked-in launcher config). The only route to the runner allow-lists, incl. `N8N_RUNNERS_STDLIB_ALLOW` for the native Python runner |
| `taskRunners.image.pullPolicy`, `taskRunners.probes.*` | Not exposed; chart default used |
| `strategy` | Main Deployment only: `Recreate` with `rollingUpdate: null` for single-main; chart default for multi-main |
| `service.type/port` | Hardcoded `ClusterIP` / `5678` |
| `service.annotations`, `service.main.annotations`, `service.webhookProcessor.annotations`, `service.sessionAffinity` | Not exposed |
| `ingress.*` | Never set. The module creates its own Ingress outside the chart (see `create_ingress`, `ingress_annotations`) |
| `httpRoute.*` | Not exposed; chart default (`enabled: false`) used |
| `persistence` | Not exposed. n8n is stateless here and needs no volume |
| `extraObjects` | Not exposed |
| `extraVolumes`, `extraVolumeMounts` | `n8n_extra_volumes` / `n8n_extra_volume_mounts`. The module appends a `credentials-overwrite` Secret volume when `n8n_credentials_overwrite_secret_ref` is set, and a `ca-bundle` Secret volume mounted at `/etc/n8n-certs/ca-bundle.crt` when `n8n_extra_ca_pem` is set (see [TLS-inspecting proxies](./tls-proxy.md)) |
| `extraContainers`, `extraInitContainers` | Not exposed |
| `dnsPolicy` | Not exposed; chart default used |
| `dnsConfig` | `n8n_dns_config` (null = not set). See [Networking](./networking.md) for `ndots` |
| `hostAliases` | Not exposed |
| `resources.main/worker/webhookProcessor` | `n8n_{main,worker,webhook}_{cpu,memory}_{request,limit}` |
| `nodeSelector`, `tolerations`, `affinity`, `nodePlacement` | Not exposed. Control placement at the node group (`node_instance_type`, `node_min`/`node_max`) |
| `securityContext` | Retired in chart 2.0; never set |
| `podSecurityContext` | Not exposed; chart default used (`fsGroup`/`runAsUser`/`runAsGroup` 1000, `runAsNonRoot: true`, `seccompProfile.type: RuntimeDefault`) |
| `containerSecurityContext` | Not exposed; chart default used: every n8n container gets `allowPrivilegeEscalation: false` and `capabilities: {drop: [ALL]}`. A custom image that needs a capability or privilege escalation has no override through this module |
| `rbac.create` | Not exposed; chart default (`false` in chart 2.0) used, so the chart creates no Role or RoleBinding |
| `serviceAccount.create/name` | `true` / `"n8n-enterprise"` by default. With `n8n_image_pull_secrets` set, the module creates the account itself as `"n8n-enterprise-pull"` (`create = false`). S3 access uses EKS Pod Identity, which needs no annotation (see [Pod Identity](./pod-identity.md)) |
| `serviceAccount.annotations`, `serviceAccount.automountServiceAccountToken` | Not exposed |
| `networkPolicy.enabled` | Not exposed; chart default (`false`) used, module creates no NetworkPolicy |
| `probes.liveness/readiness` (main, worker, webhook processor) | Not exposed; chart defaults used (`httpGet` on `/healthz` and `/healthz/readiness`) |
| `probes.worker.{liveness,readiness,startup}` | Not exposed; chart defaults used: `httpGet` probes on the worker health endpoint at `redis.healthCheck.port`, plus a startup probe that allows up to 300 seconds. An unready worker counts as disrupted for the worker PodDisruptionBudget (`n8n_worker_pdb_enabled`) |
| `lifecycle.{main,worker,webhookProcessor}.terminationGracePeriodSeconds/preStop` | `n8n_termination_grace_period` / `n8n_prestop_sleep` |
| `hpa.main` | `n8n_main_hpa_{min,max}_replicas`, `n8n_main_hpa_cpu_threshold`; maximum clamped to `1` when the minimum is `1` |
| `hpa.webhookProcessor` | Sent as `enabled = false`. The module creates the webhook-processor HPA itself (`n8n_webhook_hpa_*`) under the name the chart would use |
| `hpa.worker` | Not used; the module scales workers via `keda.worker` instead |
| `keda.enabled/worker.{minReplicaCount,maxReplicaCount,triggers}` | Hardcoded `true` / `n8n_worker_keda_{min,max}_replicas` / two hardcoded Redis-queue-depth triggers sized by `n8n_worker_keda_jobs_per_replica`. These cover the chart's own unlabelled worker deployment only. Each pool in `n8n_worker_pools` gets its own scaler on its own `jobs-<name>` queue, from the group's `keda` block |
| `keda.worker.pollingInterval/cooldownPeriod` | Hardcoded `15` / `60` |
| `keda.worker.pause/pausedReplicaCount` | `n8n_worker_keda_pause` (default `false`) / `n8n_worker_keda_paused_replica_count` (default `null`). Sent to the chart only while pause is on, so an unused feature causes no values diff |
| `keda.webhookProcessor` | Not used; the module creates the webhook HPA itself |
| `pdb.enabled/minAvailable` | Hardcoded `true` / `1`. The chart renders the main PodDisruptionBudget only when more than one main can exist, so a single main has none and a node drain can evict it |
| `webhook.url` | The webhook base URL, from `n8n_webhook_url` or the n8n domain. The chart renders `N8N_WEBHOOK_URL` from it |
| `editor.url` | The n8n domain, so OAuth redirect URLs and email links use the editor's host even when `webhook.url` differs. The chart renders `N8N_EDITOR_BASE_URL` from it |
| `webhook.enabled` | Not exposed; chart default (`true`) used |
| `executions.timeout/timeoutMax` | `n8n_execution_timeout` / `n8n_execution_timeout_max` |
| `executions.pruning.enabled/maxAge/maxCount` | `n8n_pruning_enabled` (default `true`) / `n8n_pruning_max_age` / `n8n_pruning_max_count`. `n8n_pruning_enabled` is the only way to turn pruning off: the chart computes `EXECUTIONS_DATA_PRUNE` itself and rejects a duplicate |
| `executions.concurrency` | Removed in chart 2.0.0. `n8n_execution_concurrency_limit` (default `-1`, disabled) reaches workers as `N8N_CONCURRENCY_PRODUCTION_LIMIT` in `env.worker` when it is not `-1`. n8n then uses it as each worker's concurrency instead of `queueMode.workerConcurrency` |
| `executions.data.{saveOnError,saveOnSuccess,saveOnProgress,saveManualExecutions}` | `n8n_executions_data_save_on_error` / `n8n_executions_data_save_on_success` / `n8n_executions_data_save_on_progress` / `n8n_executions_data_save_manual_executions` |
| `executions.pruning.{hardDeleteBuffer,hardDeleteInterval,softDeleteInterval}` | Not exposed; fixed at the chart defaults (1 hour buffer, 15 and 60 minute hard- and soft-delete intervals) |
| `env.shared` | Environment variables for every n8n process (main, worker, webhook processor): the module's own entries (database, Redis, timezone, proxy hops, PostgreSQL SSL and others), then `n8n_extra_env`. The chart renders literal values into a shared ConfigMap. `n8n_extra_env` rejects names the module or the chart manages; see its description |
| `env.worker` | `n8n_worker_extra_env` (worker-only), plus `N8N_CONCURRENCY_PRODUCTION_LIMIT` from `n8n_execution_concurrency_limit` when it is not `-1` |
| `env.taskRunner` | `N8N_RUNNERS_TASK_TIMEOUT` from `n8n_task_runner_timeout` when set. Empty by default, so n8n's own default applies. No other input reaches this map |
| `env.main`, `env.webhookProcessor` | Not exposed |
| `chartEnvOverrides.*` | Not exposed. The chart's way to replace a variable the chart itself computes |
| `envFrom.*` | Not exposed. The chart's way to load a whole ConfigMap or Secret you manage |
| `config.timezone` | `n8n_timezone` |
| *(no chart key)* V8 heap ceiling | `n8n_node_max_old_space_size_mb` sets `NODE_OPTIONS=--max-old-space-size=<value>` on main, worker and webhook processor (null = V8's default). Size it against the smallest of the three memory limits. `n8n_extra_env` rejects `NODE_OPTIONS` |
| `license.enabled/activationKey` | Hardcoded `true` / not set. The license key always comes from a Secret (next row) |
| `license.existingSecret` | The module-created Secret, or yours via `n8n_license_key_secret_ref`. With `n8n_license_cert_secret_ref` this key is omitted, and the offline certificate reaches the pods as `N8N_LICENSE_CERT` through `env.shared` as a `secretKeyRef` |
| `secretRefs.existingSecret` | The module-created Secret, or yours via `n8n_encryption_key_secret_ref`. The chart reads only `N8N_ENCRYPTION_KEY` from it |
| `secretRefs.env` | Not used |
| `database.{type,host,port,database,schema,user,passwordSecret}` | Fully wired, to the module's RDS instance or your `db_host`/`db_password` |
| `database.ssl.*` | `database.ssl.{enabled,rejectUnauthorized,ca}` is set only when `db_postgresdb_ssl_enabled = true` and `db_postgresdb_ssl_ca_pem` is set; `rejectUnauthorized` is then always `true`. Without a CA the module sets the `DB_POSTGRESDB_SSL_*` variables through `env.shared` instead. `cert`/`key` and `existingSecret` are not used. See [PostgreSQL TLS](./postgresql-tls.md) |
| *(no chart key)* DB health-check ping tuning | `db_ping_timeout_ms` / `db_ping_interval_seconds` / `db_ping_max_failures_before_recovery` set the `DB_PING_*` variables (null = n8n defaults). `n8n_extra_env` rejects `DB_` names |
| *(no chart key)* `DB_POSTGRESDB_CONNECTION_TIMEOUT` | `db_postgresdb_connection_timeout_ms` (null = n8n default `20000`). Bounds connection establishment and pool-slot acquisition |
| `redis.{enabled,host,port}` | The module's ElastiCache, or your `redis_host`/`redis_port` |
| `redis.tls` | Wired to `redis_transit_encryption_enabled` (default `false`, requires `create_elasticache = true`) |
| `redis.passwordSecret` | Module-managed when Redis AUTH is active |
| `redis.timeout` | `n8n_redis_timeout_threshold` (null = chart default) |
| `redis.username` | `redis_username` (null = chart default, Redis's default user) |
| `redis.prefix` | `redis_key_prefix` (null = chart default `"bull"`). Also sets `N8N_REDIS_KEY_PREFIX`. See [Redis](./redis.md) |
| `redis.worker.timeout` | `n8n_graceful_shutdown_timeout` (or a sibling) via `local.n8n_queue_worker_settings`; sets `N8N_GRACEFUL_SHUTDOWN_TIMEOUT` (null = chart default) |
| `redis.worker.lockDuration` | `n8n_queue_worker_lock_duration` (null = chart default `60000`, minimum `1000`) |
| `redis.worker.lockRenewTime` | `n8n_queue_worker_lock_renew_time` (null = chart default `10000`). At least `1000` and below the lock duration |
| `redis.worker.stalledInterval` | `n8n_queue_worker_stalled_interval` (null = chart default `30000`, minimum `1000`). `0` is not accepted |
| `redis.worker.maxStalledCount` | Removed in chart 2.0.0; n8n ignores it |
| `redis.database`, `redis.dualstack`, `redis.clusterNodes` | Not exposed; chart defaults used |
| `redis.healthCheck.enabled/port` | Not exposed; chart default used (`true`, port `5678`). Each worker serves a health endpoint on that port inside its pod, which the worker probes use |
| *(no chart key)* Redis / Bull queue metrics | `redis_exporter_enabled` deploys a `redis_exporter` beside the release. See [Observability](./observability.md) |
| `s3.enabled/bucket.name/bucket.region/auth.autoDetect` | Hardcoded `true` / the module's or your bucket / `aws_region` / hardcoded `true` (Pod Identity) |
| `s3.bucket.host`, `s3.storage.forcePathStyle`, `s3.auth.accessKeyId/secretAccessKeySecret` | Not exposed; not needed given `auth.autoDetect = true` |

## Not currently configurable

The module has no input for these chart features: `commonLabels`/`commonAnnotations`, `extraObjects`, `networkPolicy`, `extraContainers`/`extraInitContainers`, `hostAliases`, `podLabels`, `podSecurityContext`/`containerSecurityContext`, `nodePlacement`, `serviceAccount.automountServiceAccountToken`, `persistence`, `chartEnvOverrides.*`/`envFrom.*`, and the chart's own `ingress.*` block.

If you need one of them:

- Install the chart yourself from the module's values. With `create_kubernetes_resources = false` the module provisions AWS only, and you extend the `n8n_helm_values` output before you install. This is for new deployments. See [Infrastructure-only mode](./infrastructure-only.md).
- Open an [issue](https://github.com/n8n-io/terraform-aws-n8n/issues) describing the use case.
