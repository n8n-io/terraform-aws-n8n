# Upgrading the module

What to change when you upgrade to a new major version. Each major version
has a section. The [changelog](./CHANGELOG.md) lists every release.

## Upgrading to 1.0 from 0.6.x

On a release older than `0.6.x`, upgrade to `0.6.0` first. Its
[README](https://github.com/n8n-io/terraform-aws-n8n/blob/0.6.0/README.md)
and [changelog](./CHANGELOG.md) have the steps.

This release moves to n8n Helm chart `2.0.0` and, with `n8n_image_tag`
unset, from n8n 2.x to n8n 3.x. Read
[docs/upgrading-n8n.md](./docs/upgrading-n8n.md#moving-from-chart-1160-to-200)
before you apply. The changes that need a decision or an action:

- **n8n 3.0's database migration is one-way.** Run n8n's Migration Report
  and back up the database, with its encryption key, before you apply.
  Going back to n8n 2.x means restoring that backup.
- **A failed upgrade no longer rolls itself back.** The new
  `n8n_helm_atomic` defaults to `false`; earlier versions always ran the
  n8n release with `atomic` and `cleanup_on_fail` on. A failed apply now
  leaves the release as it is for you to fix forward or roll back by hand.
  Keep it `false` for this upgrade: an automatic rollback would start n8n
  2.x on a database n8n 3.x has already migrated. On a new install, a
  failed first apply is not saved to state (a Helm provider bug), so the
  next apply fails with `cannot re-use a name`; see
  `docs/troubleshooting.md`.
- **JavaScript Code node tasks stop after 60 seconds.**
  `n8n_task_runner_timeout` now defaults to `null`, so n8n 3.0's own default
  applies, instead of the `300` the module pinned. Python tasks already
  stopped at 60 on n8n 2.x. Set `n8n_task_runner_timeout = 300` to keep it.
- **Workers run 10 executions at a time instead of 100.**
  `n8n_execution_concurrency_limit` now defaults to `-1`, and n8n's own
  worker concurrency of `10` applies. Set
  `n8n_execution_concurrency_limit = 100` to keep the old value. The
  examples' benchmarks behind `10` were taken on n8n 2.x.
- **Pruning is turned off with `n8n_pruning_enabled = false`.** Chart 2.0
  rejects `EXECUTIONS_DATA_PRUNE` in `n8n_extra_env`. If you set it there,
  move it to the new input in the same change, or pruning turns on and
  deletes old executions on the next start.
- **The task runner token moves to its own Secret,
  `n8n-task-runner-token`.** The token value is unchanged. Repoint anything
  outside the module that read it from the chart's old `n8n-task-runners`
  Secret.
- **`n8n_task_runner_python_enabled` is deprecated.** `false` now fails the
  plan; use a runner image without Python instead.
- **`n8n_extra_env` and `n8n_worker_extra_env` reject more names**, no
  longer expand `$(VAR)` references, and their values become readable from
  ConfigMaps in the n8n namespace.
- **`n8n_image_tag` must be an n8n 3.x version or unset**; an n8n 2.x tag
  fails the plan.

### New inputs

- `n8n_helm_atomic` (bool, default `false`): sets `atomic` on the n8n
  Helm release. Before this input it was always `true`, together with
  `cleanup_on_fail`, which is now always `false`: it ran before the
  rollback and deleted objects the updated Deployments referenced. On
  `hashicorp/helm` 3.3.0, a failed first install with `atomic` off is not
  saved to state (hashicorp/terraform-provider-helm#1886); the recovery is
  in `docs/troubleshooting.md`, and `true` is safe for a first install onto a
  new database (it does not undo anything n8n migrated in an existing one). See the action list above and
  [docs/upgrading-n8n.md](./docs/upgrading-n8n.md#rolling-back). The
  cluster controller releases stay atomic.
- `n8n_pruning_enabled` (bool, default `true`): turns n8n's execution
  pruning on or off through the chart's `executions.pruning.enabled`. On
  chart 2.0 this is the only way to turn pruning off, because the chart
  computes `EXECUTIONS_DATA_PRUNE` itself and rejects it in `n8n_extra_env`.

- `create_kubernetes_resources` (default `true`): set it to `false` for an
  infrastructure-only deployment. The module then makes no call to the
  Kubernetes API and creates no `kubernetes_*` or `helm_*` resource, so a
  cluster operator installs the controllers and n8n with Helm, Argo CD or
  Flux. Apart from the Route 53 alias records, the AWS side is not affected:
  the EKS cluster and node group, the EKS add-ons, RDS, ElastiCache, S3, the ACM certificate, and the IAM roles and
  Pod Identity associations each keep following the input that already
  controls them (`create_eks`, `create_ebs_csi`, `create_database`,
  `create_elasticache`, `create_s3_bucket`, `route53_zone_id`, and on an
  existing cluster `install_lbc` and `install_cluster_autoscaler` for the
  controller IAM). It skips the controller releases, the `gp3` StorageClass, the
  namespace, every Secret, the n8n release, the webhook autoscaler, both
  PodDisruptionBudgets, the Ingress and the Route 53 alias records, so the
  caller creates the DNS records for the load balancer behind its own
  Ingress. It also overrides the existing `install_*`, `create_namespace`, `create_ingress`
  and related toggles without a warning. No change for existing callers: the
  default plans exactly as before, and four `moved` blocks cover the
  resources that gained a `count` (`helm_release.n8n`,
  `random_password.task_runner_token`,
  `kubernetes_secret_v1.n8n_task_runner_token`,
  `time_sleep.wait_for_alb_cleanup`).
  - **New deployments only.** Setting it to `false` on a running deployment
    makes Terraform uninstall n8n and the controllers and delete the Secrets
    and the namespace it created, with everything in that namespace,
    including Secrets you named through a `*_secret_ref` input. A namespace
    you supplied (`create_namespace = false`) is not deleted, and neither are
    the objects you created in it, but Terraform still uninstalls the release
    and deletes the Secrets it created there. Back up the n8n encryption key
    from the current Secret to a store outside the cluster first, and put
    that same key into the Secret the operator creates.
    There is no migration path.
  - New sensitive output `n8n_helm_values`: the YAML the module passes to its
    own n8n release, for the operator to install with. The rendered values on
    the default path are unchanged. New outputs `n8n_chart_repository` and
    `n8n_chart_version` name the chart those values are written for.
    The two plan-time rules the n8n release enforces on the default path, a
    chart that cannot render worker pools and an n8n image below 3.x, move
    to this output in infrastructure-only mode, so both still fail the plan.
  - In this mode the operator owns the application secrets. The module
    generates no encryption key and no task runner token, the
    `n8n_encryption_key` output is `null`, and `n8n_license_key` and
    `n8n_encryption_key` must be `null` (a plan-time error otherwise, because
    the value would be stored in state unused). The license rule relaxes
    there to at most one of `n8n_license_key_secret_ref` and
    `n8n_license_cert_secret_ref`.
  - `modules/controllers` takes the same input. It gates the four Helm
    releases and the StorageClass only; the IAM roles, Pod Identity
    associations and the EBS CSI add-on keep their existing gates.
  - New example [`examples/infrastructure-only`](./examples/infrastructure-only/)
    and reference page [docs/infrastructure-only.md](./docs/infrastructure-only.md).
    The example turns Redis TLS and AUTH on by default
    (`redis_transit_encryption_enabled = true`), unlike `examples/small`.
  - Checked live on AWS (`us-east-1`, `examples/infrastructure-only`, chart
    2.0.0): the whole module applies with no `kubernetes` or `helm` provider
    block and no kubeconfig, and a following plan is empty. An operator then
    installed the four controllers, created the Secrets and installed n8n
    from `n8n_helm_values`; the chart accepted the values with those
    Secrets, n8n served over HTTPS behind an Ingress built from the
    outputs, and the smoke test passed. Teardown in the documented order
    left nothing behind. One deployment, one region, one chart version.
  - `tests/scripts/smoke-test.sh` takes `SMOKE_SKIP_STORAGECLASS=true` to skip
    the default-StorageClass and gp3-provisioner checks, which fail on an
    infrastructure-only deployment that has no StorageClass.
- `n8n_otel_exporter_otlp_headers_secret_ref`: reads the OTLP header string
  (`N8N_OTEL_EXPORTER_OTLP_HEADERS`) from a caller-managed Kubernetes Secret,
  rendered into `env.shared` as a `secretKeyRef`. The value stays out of
  Terraform state, the Helm release and the chart 2.0 env ConfigMaps, where
  the literal `n8n_otel_exporter_otlp_headers` now lands. Mutually exclusive
  with `n8n_otel_exporter_otlp_headers`.

### Changed behavior

- **`n8n_task_runner_timeout` now defaults to `null`** (was `300`). The
  module then sends no `N8N_RUNNERS_TASK_TIMEOUT`, and n8n's own default
  applies: 60 seconds on n8n 3.x. Set `300` to keep the old limit.
- **The n8n Helm release is no longer atomic by default.** See
  `n8n_helm_atomic` under [New inputs](#new-inputs). `docs/troubleshooting.md` and
  `docs/postgresql-tls.md` now describe both settings.

- **Breaking: this module's Helm values now target the n8n chart's 2.0
  input schema** (env as per-component maps,
  [n8n-io/n8n-hosting#250](https://github.com/n8n-io/n8n-hosting/pull/250);
  [#203](https://github.com/n8n-io/terraform-aws-n8n/issues/203)), with no 1.x
  compatibility path. Chart 2.0 drops the `config.extraEnv` /
  `redis.extraEnv` / `s3.storage.extraEnv` / `queueMode.workerExtraEnv` /
  `webhookProcessor.extraEnv` / `webhook.extraEnv` / `executions.extraEnv` /
  `taskRunners.extraEnv` lists in favor of flat `env.<component>` maps; every
  env var this module previously passed through those extraEnv-style lists
  (`n8n_extra_env` / `n8n_worker_extra_env` / each `n8n_worker_pools[*].extra_env`,
  plus the module's own managed entries) now lands in `env.shared` (main,
  worker, and webhook processor) or `env.worker` (workers and
  `n8n_worker_pools` pools only) instead — except n8n's public editor and
  webhook URLs, which now come from the chart's `editor.url` / `webhook.url`
  fields rather than `env.shared`, and Secret-backed values (the encryption
  key, license key, task-runner auth token), which still reach pods as
  `secretKeyRef`s, not plain `env.shared` values.
  `n8n_extra_env`, `n8n_worker_extra_env`, and each
  `n8n_worker_pools[*].extra_env` keep the same
  `list(object({ name, value }))` shape and reach the same pods. Callers can
  see these differences:
  - **More names are rejected at plan.** Chart 2.0 fails the render when an
    env map repeats a name it computes itself, where chart 1.x rendered a
    second env entry that won. `EXECUTIONS_TIMEOUT`,
    `EXECUTIONS_TIMEOUT_MAX`, `EXECUTIONS_DATA_PRUNE`,
    `EXECUTIONS_DATA_MAX_AGE`, `EXECUTIONS_DATA_PRUNE_MAX_COUNT`,
    `EXECUTIONS_DATA_HARD_DELETE_BUFFER`,
    `EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL`,
    `EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL` and
    `N8N_DEPLOYMENT_ARTIFACT` are now reserved. Use `n8n_execution_timeout`,
    `n8n_execution_timeout_max`, `n8n_pruning_enabled`, `n8n_pruning_max_age`
    and `n8n_pruning_max_count` instead. The hard-delete buffer and
    intervals are fixed by the module and can no longer be overridden. If
    you set `EXECUTIONS_DATA_PRUNE = "false"`, replace it with
    `n8n_pruning_enabled = false` in the same change, or pruning turns on.
  - **`$(VAR)` references are no longer expanded.** Literal values now reach
    pods through ConfigMap data loaded with `envFrom`, and Kubernetes only
    expands `$(VAR)` in explicit `env[].value` entries. A value such as
    `HTTPS_PROXY = "$(HTTP_PROXY)"` now arrives as that literal text. Write
    the full value instead.
  - **Literal values are readable from ConfigMaps.** Anyone who can read
    ConfigMaps in the n8n namespace can read them, which includes
    `n8n_otel_exporter_otlp_headers` and `n8n_log_streaming_destinations`.
    Use `n8n_otel_exporter_otlp_headers_secret_ref` for collector
    credentials.
  - The Kubernetes Secret `secretRefs.existingSecret` points at
    (`kubernetes_secret.n8n`, or the caller's own Secret via
    `n8n_encryption_key_secret_ref`) is now read for only `N8N_ENCRYPTION_KEY`.
    `N8N_HOST`, `N8N_PORT`, and `N8N_PROTOCOL` are no longer read from it.
    `n8n_encryption_key_secret_ref`'s caller-supplied Secret therefore only
    needs `N8N_ENCRYPTION_KEY` now; the other three keys it previously had
    to carry are ignored if still present. (The module-managed Secret can
    still carry a second key, `N8N_LICENSE_ACTIVATION_KEY`, on the
    module-managed license path — that key reaches the chart independently
    through `license.existingSecret`, not through `secretRefs.existingSecret`.)
    The module-managed Secret still writes `N8N_HOST`, `N8N_PORT` and
    `N8N_PROTOCOL` with their 0.6.0 values, unread by chart 2.0, so a chart
    1.x pod that starts during the upgrade or after a rollback can still
    start. They will be removed once rolling back to chart 1.x is no longer
    supported.
  - n8n's public editor and webhook URLs, for n8n images that already
    satisfy the chart's minimum supported version, are now set via the
    chart's `editor.url` / `webhook.url` values (derived from `n8n_domain`
    and the module's webhook base URL) instead of literal
    `N8N_EDITOR_BASE_URL` / `WEBHOOK_URL` env entries. The effective URLs
    are unchanged. For an image tag that may predate n8n 2.30.0 (where the
    deprecated `WEBHOOK_URL` name was still the only one n8n read), the
    module keeps emitting legacy `WEBHOOK_URL` through `env.shared`
    alongside `webhook.url` as a fallback.
  - `n8n_worker_concurrency` is now nullable, defaulting to `null`: the
    module then omits `queueMode.workerConcurrency` entirely and n8n's own
    built-in default (`10`) applies, rather than the module always sending
    `10` as before. Chart 2.0 fails to render if `queueMode.workerConcurrency`
    is set together with `N8N_CONCURRENCY_PRODUCTION_LIMIT` on workers,
    because n8n honors the production limit for worker job concurrency
    regardless of `workerConcurrency`, so the chart rejects the pair as a
    conflict. Chart `2.0.0` removed `executions.concurrency.productionLimit`,
    so a non-`-1` `n8n_execution_concurrency_limit` now reaches workers as
    `N8N_CONCURRENCY_PRODUCTION_LIMIT` in `env.worker`. `n8n_execution_concurrency_limit`'s
    default changes from `100` to `-1` (n8n's own "unlimited" sentinel) so
    the pair no longer conflicts by default; it remains an ordinary,
    overridable input beyond that;
    a new plan-time validation rejects setting `n8n_worker_concurrency`
    together with a non-`-1` `n8n_execution_concurrency_limit`, and
    `n8n_extra_env`/`n8n_worker_extra_env`/a worker pool's `extra_env` reject
    the raw `N8N_CONCURRENCY_PRODUCTION_LIMIT` name whenever
    `n8n_worker_concurrency` is set or `n8n_execution_concurrency_limit` is
    not `-1`, closing the same chart-2.0 render failure reached a different
    way.
    **Behavior change for callers who left both at their old defaults:**
    under chart 1.x the module always sent both values and n8n actually ran
    workers at `n8n_execution_concurrency_limit`'s old default of `100`
    (`n8n_worker_concurrency`'s old default of `10` never took effect); with
    `n8n_worker_concurrency` now `null` by default, the effective default
    becomes n8n's own worker concurrency of `10`. Set
    `n8n_execution_concurrency_limit` explicitly to recover the old
    effective value. `examples/medium` and `examples/large` were both
    re-benchmarked on a pre-release chart 2.0 build (the
    n8n-io/n8n-hosting#250 tree, before `2.0.0-rc.1` was published; not
    re-run on `2.0.0-rc.1`) and now set `n8n_worker_concurrency = 10`
    (the old effective `200` and `2000` bought no throughput and cost tail
    latency; see each `main.tf` for the measured basis and its limits).
  - `examples/large`: the shipped PgBouncer (4 replicas at 500m CPU) was the
    first limiter at about 600-620 req/s. It is now 8 replicas at 1000m
    (PgBouncer is single-threaded, so only replicas add capacity), measured
    at about 900-1,000 req/s sustained (itself a noisy, bistable range near a
    Postgres lock-contention ceiling — see `examples/large/pgbouncer.tf` and
    its README), and `STATS_USERS=n8n` is set so `SHOW POOLS`/`STATS` work;
    the PgBouncer PodDisruptionBudget moves from `min_available = 1` to
    `max_unavailable = 1` so a drain can still take at most one of the now
    8 replicas regardless of count. The Kubernetes provider replaces a
    PodDisruptionBudget whose `spec` changes, so the budget is deleted and
    recreated during this apply: avoid node drains until it completes.
    The example's README no longer claims
    2,400 req/s peaks: its average target is restated as about 580-700
    req/s, with the measured ceiling stated beside it.
  - Every n8n pod rolls once on the upgrade to chart 2.0, as on any chart
    version bump.
  - At single-main (`n8n_main_hpa_min_replicas = 1`), chart 2.0 renders no
    main `PodDisruptionBudget` at all, rather than one with
    `minAvailable = 0` as chart 1.x did: `templates/pdb.yaml` only renders
    the object when a second main pod can exist. The module still sends
    `minAvailable = 1` unconditionally (`local.n8n_main_pdb_min_available`
    is gone); the chart's own single-main gate makes that value moot there.
    Node drains and managed node updates can still evict the only main
    either way. See `docs/upgrading-n8n.md#single-main-maintenance`.
  - **Default `n8n_chart_version` moves to `"2.0.0"`** (was `"1.16.0"`),
    published at the existing default `n8n_chart_repository`
    (`oci://ghcr.io/n8n-io/n8n-helm-chart`; appVersion `3.4.1`).
    **With `n8n_image_tag` unset, this also upgrades n8n from 2.x to 3.x.**
    n8n 3.0 changes the database on its first start and n8n 2.x cannot run
    against it, so the upgrade is one-way: run n8n's Migration Report and
    back up the database first. n8n 3.0 also lowers several defaults the
    module leaves to n8n (Compression node limits, unverified community
    packages, Content-Security-Policy enforcement, Chat Hub), turns on
    encryption key rotation, and stops reading several environment
    variables. `n8n_chart_version` now requires a chart `2.x`: a 1.x chart
    silently ignores this module's `env.shared`/`env.worker` values and the
    deployment would run with no n8n configuration at all. See
    `docs/upgrading-n8n.md#moving-from-chart-1160-to-200` for the full
    upgrade notes and the rollback procedure. **`terraform plan` now fails
    when `n8n_image_tag` pins an n8n version below 3.0** (or, for a custom
    image whose `n8n_image_tag` carries no version, when
    `n8n_task_runner_image_tag` does; an unset `n8n_image_tag` is never
    checked, because the chart's own n8n 3.x version applies): chart `2.0.0` sets up task
    runners for n8n 3.x, and an n8n 2.x main stops with a missing-token
    error. Callers pinning an n8n 2.x tag must move to an n8n 3.x tag or
    leave it unset. The chart
    `2.0.0` release candidates (`2.0.0-rc.N`) are rejected at plan, because
    they do not render the values the module now sends.
  - Chart `2.0.0` changes the module adapts to:
    `serviceAccount.awsRoleArn` is no longer sent (S3 uses EKS Pod Identity,
    which needs no annotation); `hpa.webhookProcessor` is sent as
    `enabled = false`, because chart `2.0.0` would otherwise render an HPA
    with the same name as the one in `scaling.tf` and fail the apply; and
    `N8N_RUNNERS_TASK_TIMEOUT` is now also set in `env.taskRunner` when
    `n8n_task_runner_timeout` is set, because the runner sidecar applies the
    limit too, so the value reaches both.
  - **`n8n_task_runner_python_enabled` is deprecated.** Chart `2.0.0` removed
    `taskRunners.nativePythonRunner`: the runner image decides whether Python
    runs, and the default `n8nio/runners` image runs it. `true` (the default)
    still plans and has no effect. `false` now fails the plan; use a runner
    image without Python through `n8n_task_runner_image_repository` and
    `n8n_task_runner_image_tag` instead. `tests/scripts/smoke-test.sh` now
    runs its Python Code node on chart 2.x whenever the worker has a runner
    sidecar; it used to key on `taskRunners.nativePythonRunner`, so on chart
    2.x it silently tested JavaScript only. Set `SMOKE_SKIP_PYTHON=true` for a
    runner image without Python. When it cannot tell whether Python is on, it
    now warns instead of skipping silently.
  - `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS` and `N8N_NATIVE_PYTHON_RUNNER`
    move from the module-managed names to the deprecated names that
    `n8n_extra_env`, `n8n_worker_extra_env` and a pool's `extra_env` reject.
    Both stay rejected; only the error message changes.
  - **`n8n_chart_version` now rejects any chart `1.x` at plan time**, via a
    new validation on the variable (`variables.tf`): the module passes n8n's
    environment through chart 2.0's `env.shared`/`env.worker` maps
    (`helm_release.n8n`), which a chart `1.x` silently ignores in favor of
    its own pre-2.0 `config.extraEnv` list, so n8n would start with no
    database, Redis, encryption key, or any other configuration at all.
    Mirrored into `examples/worker-pools/variables.tf`'s own
    `n8n_chart_version`. This makes every chart-`1.x`-specific version gate
    elsewhere in the module dead code, now removed along with the
    `tests/defaults.tftest.hcl` cases that only exercised it:
    `local.n8n_chart_renders_postgres_ssl_enabled` (its `DB_POSTGRESDB_SSL_ENABLED`
    chart-detection logic is gone — every accepted chart now renders it
    unconditionally, see the entry below), the `n8n_worker_keda_pause_supported`
    gate and its matching plan-time check (KEDA worker pause is readable on
    every chart this module now accepts), `local.n8n_chart_version_parts`,
    the major/minor branch of `local.n8n_image_known_current` (now always
    true), and `n8n_worker_pools`'s pre-2.0-preview branch of its
    chart-prerelease exemption (a pre-2.0 preview can no longer reach that
    check at all, since `n8n_chart_version`'s own validation rejects it
    first). `local.n8n_chart_has_worker_only_runners`'s verified-chart
    allowlist narrows from six 1.x releases to `2.0.0` alone, for the same
    reason (`n8n_chart_version` rejects the `2.0.0-rc.N` candidates).
  - **`N8N_CONCURRENCY_PRODUCTION_LIMIT` is now also reserved in a worker
    pool's `extra_env`** (each `n8n_worker_pools[*].extra_env`) whenever any
    `n8n_worker_pools` entry sets its own `concurrency`, not only when the
    module-wide `n8n_worker_concurrency`/`n8n_execution_concurrency_limit`
    conflict applies: a pool's `concurrency` renders
    `queueMode.workerGroups[].concurrency`, which the chart's
    worker-concurrency validation treats the same as the module-wide
    `queueMode.workerConcurrency`, so a literal
    `N8N_CONCURRENCY_PRODUCTION_LIMIT` in that same pool's `extra_env` fails
    the Helm render the same way.
  - `n8n_worker_pools`'s chart-prerelease exemption (`n8n_worker_pools_chart_verified`)
    is now an allowlist rather than a blacklist: only a prerelease tag
    starting with `preview.` (such as `2.0.0-preview.workerpools.1`, the
    tag the `preview/worker-pools` branch's own `Preview chart` action
    publishes) is exempt automatically. An upstream release candidate (a
    version matching `-rc.<N>`, such as `2.0.0-rc.1`), a `-beta.N` build, or
    a `-alpha.N` build no longer passes: that suffix is cut from the
    chart's `main` branch, which does not carry `queueMode.workerGroups`
    (n8n-io/n8n-hosting#189, merged only to the `preview/worker-pools`
    branch). `2.0.0-rc.1`'s `values.yaml` has no `queueMode.workerGroups`
    at all, so a caller relying on the old blanket prerelease exemption
    with worker pools configured now fails at plan with
    `n8n_worker_pools_chart_error` instead of applying cleanly with no
    pool behind it. No chart `2.x` build of `preview/worker-pools` exists
    yet, so `examples/worker-pools` cannot currently be deployed until
    upstream rebases that branch onto the `2.0` env model. Pin a chart
    `2.x` `preview.workerpools.*` build once one exists, or set
    `n8n_worker_pools_chart_verified = true` against a verified private
    mirror; see `examples/worker-pools/README.md`.
  - The `DB_POSTGRESDB_SSL_ENABLED` chart-renders-it-for-me gate
    (`local.n8n_chart_renders_postgres_ssl_enabled`) is gone: since
    `n8n_chart_version` now requires chart major `2` or higher, chart 2.0
    always renders `database.ssl.enabled` as `DB_POSTGRESDB_SSL_ENABLED`
    unconditionally, so the module unconditionally omits its own entry
    whenever a CA is delivered (`postgres_ssl_ca_active`), rather than
    checking which chart version is pinned first. Sending the module's own
    entry alongside it through `env.shared` would fail the chart's
    `n8n.validateEnv` render outright on a duplicate name, rather than
    Kubernetes silently keeping one copy as on chart 1.x.
  - `N8N_LICENSE_CERT` (`n8n_license_cert_secret_ref`, offline license
    activation) and `NODE_EXTRA_CA_CERTS` (`n8n_extra_ca_pem`, extra CA
    trust) now render through `env.shared` as chart 2.0
    `{ secretKeyRef }` / literal map values, rather than the chart 1.x
    `config.extraEnv` list; the effective pods, mounts and annotations are
    unchanged. `kubernetes_secret.n8n` is now created whenever at least one
    of the encryption key (`n8n_encryption_key_secret_ref == null`) or the
    license key (`n8n_license_key_secret_ref == null` and
    `n8n_license_cert_secret_ref == null`) still needs a module-managed
    home; the validation that `n8n_encryption_key_secret_ref` requires a
    caller-managed license Secret is dropped, because chart 2.0's
    `secretRefs.existingSecret` and `license.existingSecret` are independent
    values and no longer have to share one Secret.
  - Values chart 2.0 removed, and fails the render on, are no
    longer sent: `database.useExternal`, `redis.useExternal`,
    `s3.storage.mode` (`s3.enabled` alone selects the `s3` binary data mode),
    `taskRunners.broker.listenAddress` (the broker listens on localhost) and
    `taskRunners.authToken.value`. The task runner token now lives in a new
    module-managed Secret, `kubernetes_secret_v1.n8n_task_runner_token` (key
    `N8N_RUNNERS_AUTH_TOKEN`), referenced through
    `taskRunners.authToken.existingSecret`, so it never depends on the core
    Secret, which may be the caller's own.
  - **The task runner token moves to its own Kubernetes Secret,
    `n8n-task-runner-token`** (key `N8N_RUNNERS_AUTH_TOKEN`), created by
    Terraform before the Helm upgrade. The token value does not change:
    `random_password.task_runner_token` stays in state. Chart `1.x`'s own
    Secret, `n8n-task-runners`, is deleted by the chart upgrade, so repoint
    anything outside the module that read the token from it (an External
    Secrets sync, a backup job, a sidecar). A rollback to the `0.6.x` line
    sends the token inline again and recreates the chart's Secret. See
    `docs/upgrading-n8n.md#moving-from-chart-1160-to-200`.

### Fixes that need attention

- **Slack and Telegram human-in-the-loop callbacks returned 404.** n8n serves
  them at `/webhook-waiting-slack` and `/webhook-waiting-telegram`. These are
  separate paths, which the `/webhook-waiting` prefix does not match, so the
  module-managed Ingress sent them to the main pods, where production webhooks
  are disabled. Approval buttons from a Slack or Telegram "Send and wait for
  response" node with a captured responder never resumed the execution. Both
  paths are now in `n8n_webhook_path_prefixes` and routed to the webhook
  processors
  ([#211](https://github.com/n8n-io/terraform-aws-n8n/issues/211)).

  The next apply updates the Ingress in place and adds two rules per hostname
  to the HTTPS listener. An ALB that the module does not share stays well
  inside the default quota of 100 rules. If you share the ALB with other
  Ingresses through `ingress_annotations`, check that it has room for the
  extra rules. Terraform does not wait for the AWS Load Balancer Controller on
  an update, so a rule that the controller could not create shows up in the
  controller's events on the Ingress, not as a failed apply.

  When the module manages the Route 53 alias (`route53_zone_id` set and
  `create_ingress = true`), the plan also lists the alias records, such as
  `aws_route53_record.n8n_alias`, as in-place updates. Their target is read
  from the load balancer behind the Ingress, which Terraform cannot know
  until the Ingress update is applied. The load balancer stays the same, so
  the apply leaves the records unchanged.

  With `create_ingress = false`, an Ingress that iterates
  `n8n_webhook_path_prefixes` picks up both paths on the next apply, including
  on a public load balancer, which is where Slack and Telegram need to reach
  them. An Ingress that hardcodes the prefixes needs both paths added by hand.
  The two entries are appended to the list, so existing positions do not
  change. The list grows from five entries to seven, so a caller that asserts
  its exact length needs that assertion updated.

- **`db_postgresdb_ssl_ca_pem` now measures its 131,050-byte limit in UTF-8
  bytes after trimming, not characters** (#209). Terraform's `length()`
  counts a CRLF line break once, so a bundle saved with Windows line endings
  could pass the plan and then fail every main, worker, and webhook-processor
  container with `argument list too long`. CRLF line endings now count two
  bytes per line break. The ASCII-only rule that stood in for a byte count is
  removed. The module now checks only the PEM framing and the size, so
  non-ASCII text inside the bundle, such as a label line between
  certificates, is accepted. It does not parse the certificates; n8n does
  that when it connects. Upgrade note: the limit also applies when the CA is
  not delivered (`db_postgresdb_ssl_enabled = false`). A CRLF bundle near the
  limit that used to plan with only a warning now fails the plan. Convert it
  to LF line endings, trim it, or remove it.
