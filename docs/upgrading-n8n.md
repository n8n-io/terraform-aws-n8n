# Upgrading n8n

How to change the n8n version on an existing deployment. To upgrade the module itself, see [UPGRADING.md](../UPGRADING.md).

## Version inputs

| Input | Controls | Default |
| --- | --- | --- |
| `n8n_chart_version` | The [n8n Helm chart](https://github.com/n8n-io/n8n-hosting/tree/main/charts/n8n) version: its templates, defaults and accepted values. | `"2.0.0"` |
| `n8n_image_tag` | The n8n image the pods run. | `null`: the chart's default (`3.4.1` on chart `2.0.0`) |
| `n8n_task_runner_image_tag` | The task runner image. | `null`: the application image tag |

Pin `n8n_image_tag` in production. With it unset, a chart bump also moves n8n to that chart's default version.

If `n8n_image_tag` is a custom tag, set `n8n_task_runner_image_tag` to the n8n version the image is built on.

## Before you upgrade

1. Read n8n's breaking changes for every major version you cross: [v2.0](https://docs.n8n.io/2-0-breaking-changes/) and [v3.0](https://docs.n8n.io/changelog/v30-breaking-changes).
2. Check whether the target n8n version needs a newer chart. Compare `helm show values oci://ghcr.io/n8n-io/n8n-helm-chart/n8n --version <candidate>` with the pinned version.
3. Take an RDS snapshot, or back up your external database, and verify it. Helm cannot roll back database migrations.
4. On multi-main (`n8n_main_hpa_min_replicas > 1`, the default), confirm `n8n_license_detach_floating_on_shutdown` is `false`. See [Multi-main crash-loops after a rolling restart](./troubleshooting.md#multi-main-crash-loops-after-a-rolling-restart-helm-stuck-in-pending-rollback).
5. If you pin `n8n_image_tag` above the chart's default version, check its webhook routes. The module's Ingress sends only the paths in the `n8n_webhook_path_prefixes` output to the webhook processors. A newer n8n can register a route that the list lacks, and requests to it then never run a workflow. Compare the output with the routes in the `if (this.webhooksEnabled)` block of `https://github.com/n8n-io/n8n/blob/n8n@<version>/packages/cli/src/abstract-server.ts`. If a route is missing, open an issue. Until a release adds it, route the path yourself with `create_ingress = false`.

## Upgrade

1. Set `n8n_image_tag`, and `n8n_chart_version` if the chart changes. With a custom image tag, also set `n8n_task_runner_image_tag`.
2. Run `terraform plan`. Review the diff and any warnings.
3. Run `terraform apply` and watch the main pods:

   ```bash
   kubectl get pods -n <namespace> -l app.kubernetes.io/component=main -w
   ```

4. Confirm the running version:

   ```bash
   kubectl exec -n <namespace> <main-pod> -c n8n-main -- n8n --version
   ```

Every chart bump rolls every n8n pod once.

A failed upgrade fails the apply and leaves the release as it is, because `n8n_helm_atomic` defaults to `false`. Fix the cause and apply again, or follow [Rolling back](#rolling-back).

## Moving from chart 1.16.0 to 2.0.0

Chart `2.0.0` is the default and the only chart major this module version supports. With `n8n_image_tag` unset, this upgrade also moves n8n from 2.x to 3.x. That move is one-way.

What changes:

- n8n moves to 3.x. Its database migration cannot be reverted.
- A failed upgrade no longer rolls itself back.
- JavaScript Code node tasks stop after 60 seconds, not 300.
- Workers run 10 executions at a time, not 100.
- Pruning can only be turned off with `n8n_pruning_enabled = false`.
- The task runner token moves to its own Secret, `n8n-task-runner-token`.
- `n8n_task_runner_python_enabled = false` fails the plan.
- `n8n_extra_env` rejects more names, no longer expands `$(VAR)`, and its values are readable from ConfigMaps.

### Before you apply

1. In n8n 2.x, open **Settings > Migration Report** as an owner or admin. Fix everything marked "Upgrade blocked" or "Executions will fail". See n8n's [Migration Report guide](https://docs.n8n.io/changelog/v30-migration-tool) and [3.0 breaking changes](https://docs.n8n.io/changelog/v30-breaking-changes/).
2. Back up the database. Keep the encryption key with the backup.
3. Work through the sections below and change your inputs where they apply.
4. Leave `n8n_image_tag` unset, or set it to an n8n 3.x version. The plan fails on a tag below 3.0, because an n8n 2.x image cannot start on chart `2.0.0`. For a custom image whose tag carries no version, the plan checks `n8n_task_runner_image_tag` instead. Do not split the chart upgrade from the n8n upgrade.
5. Leave `n8n_helm_atomic` at `false`.
6. If the database is large, raise `n8n_helm_timeout` (default `600` seconds) for this apply. n8n 3.0 migrates when the first main pod starts, and the apply fails if the release is not ready in time.
7. Apply in a low-traffic window. Avoid node drains and node group updates until the release reports `deployed`.

### n8n 3.0 changes

| Change | What to do |
| --- | --- |
| JavaScript Code node tasks time out after 60 seconds (was 300). `n8n_task_runner_timeout` now defaults to `null`. | Set `n8n_task_runner_timeout = 300` to keep the old limit. This also raises the Python limit to 300. |
| Compression node limits drop to 256 MiB decompressed and 1,000 archive entries. | To keep the old limits, set `n8n_compression_max_decompressed_size_bytes = 2147483648` and `n8n_compression_max_zip_entries = 5000`. |
| Unverified community packages are no longer installed or loaded. | Set `n8n_unverified_packages_enabled = true` to keep them. |
| With `N8N_COMMUNITY_PACKAGES_MANAGED_BY_ENV=true`, an unverified package in `N8N_COMMUNITY_PACKAGES` stops main from starting. | Set `n8n_unverified_packages_enabled = true` or remove the package before you apply. |
| SSRF protection, if you enabled it, also blocks `100.64.0.0/10`, `::/128`, `2002::/16` and `64:ff9b::/96`. | Add any range your workflows call to `N8N_SSRF_ALLOWED_IP_RANGES`. Some pod networks use `100.64.0.0/10`. |
| Content-Security-Policy is enforced, and Chat Hub is off. | The module has no inputs for these. Use `n8n_extra_env`; the chart's `UPGRADING.md` lists the variables. |
| Encryption key rotation is on. On first start, main creates a data key in the database and exits if it cannot. | With `create_database = false`, make sure n8n's database user can write to n8n's tables. |
| n8n no longer reads `N8N_DB_PING_TIMEOUT`, `N8N_WORKFLOW_TAGS_DISABLED`, `N8N_PRE_EXECUTE_ERROR_CREATES_EXECUTION`, `N8N_MIGRATE_FS_STORAGE_PATH`, `N8N_AGENTS_SKILLS_HUB_ENABLED`, `N8N_ENV_FEAT_CRED_SHARING`, `N8N_INSTANCE_AI_LOCAL_GATEWAY_DISABLED` or `N8N_INSTANCE_AI_GATEWAY_API_KEY`. | Remove them from `n8n_extra_env` and `n8n_worker_extra_env`. Use `db_ping_timeout_ms` for the ping timeout. The module does not reject them. |
| The runner image decides whether Python runs. `n8n_task_runner_python_enabled` is deprecated. | Remove `n8n_task_runner_python_enabled = false`; it fails the plan. Use a runner image without Python instead. |
| Custom runner config (`n8n_task_runner_custom_config`). | Add `--no-experimental-webstorage` to the JavaScript runner's arguments in your `n8n-task-runners.json`. |
| The n8n image no longer includes GraphicsMagick. | Install it in your own image if a derived image or an Execute Command node calls `gm`. |

### Failed upgrades do not roll back

`n8n_helm_atomic` defaults to `false`. A Helm rollback restores Kubernetes objects but not the database. Once an n8n 3.x pod has started, a rollback would start n8n 2.x on a database it cannot run on.

If the upgrade fails, the apply fails and the release stays as it is. Inspect it, then fix the cause and apply again, or follow [Rolling back](#rolling-back).

- The retry can end with `Provider produced inconsistent result after apply` even though the upgrade succeeded. See [Troubleshooting](./troubleshooting.md#terraform-apply-provider-produced-inconsistent-result-after-fixing-a-failed-n8n-upgrade).
- Once you run n8n 3.x, you can set `n8n_helm_atomic = true` for upgrades that carry no one-way migration.
- The flag covers the n8n release only. The cluster controller releases stay atomic.

### Worker concurrency

Workers now run 10 executions at a time by default. Earlier versions ran 100, the old default of `n8n_execution_concurrency_limit`.

- `n8n_worker_concurrency` defaults to `null`: n8n's own default of `10` applies.
- `n8n_execution_concurrency_limit` defaults to `-1` (unlimited). A different value sets `N8N_CONCURRENCY_PRODUCTION_LIMIT` on workers.
- Set one or the other. Setting `n8n_worker_concurrency` together with a limit other than `-1` fails the plan.

To keep the old behavior, set `n8n_execution_concurrency_limit = 100`.

### `n8n_extra_env` and `n8n_worker_extra_env`

The inputs keep their shape and reach the same pods. Check three things.

**More names fail the plan.** Replace or remove these entries:

| Name | Use instead |
| --- | --- |
| `EXECUTIONS_TIMEOUT`, `EXECUTIONS_TIMEOUT_MAX` | `n8n_execution_timeout`, `n8n_execution_timeout_max` |
| `EXECUTIONS_DATA_MAX_AGE`, `EXECUTIONS_DATA_PRUNE_MAX_COUNT` | `n8n_pruning_max_age`, `n8n_pruning_max_count` |
| `EXECUTIONS_DATA_PRUNE` | `n8n_pruning_enabled` |
| `EXECUTIONS_DATA_HARD_DELETE_BUFFER`, `EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL`, `EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL` | Nothing. The module fixes them at the chart's defaults (1 hour, 15 minutes, 60 minutes). Remove the entries. |
| `N8N_DEPLOYMENT_ARTIFACT` | Nothing. The chart sets it. Remove the entry. |
| `N8N_CONCURRENCY_PRODUCTION_LIMIT` | Rejected when `n8n_worker_concurrency` is set, `n8n_execution_concurrency_limit` is not `-1`, or a worker pool sets `concurrency`. |

If you set `EXECUTIONS_DATA_PRUNE = "false"`, add `n8n_pruning_enabled = false` in the same change. Without it, pruning turns on and the next start deletes executions older than `n8n_pruning_max_age` or beyond `n8n_pruning_max_count`.

**`$(VAR)` references are no longer expanded.** A value such as `HTTPS_PROXY = "$(HTTP_PROXY)"` reaches the pod as that literal text, with no error. Write the full value in each entry.

**Values are readable from ConfigMaps.** Anyone who can read ConfigMaps in the n8n namespace can read them. The same applies to `n8n_otel_exporter_otlp_headers` and `n8n_log_streaming_destinations`. For collector credentials, use `n8n_otel_exporter_otlp_headers_secret_ref`.

### Secrets

**Task runner token.** The module writes the token to a new Secret, `n8n-task-runner-token` (key `N8N_RUNNERS_AUTH_TOKEN`). The token value does not change. The upgrade removes the chart's old `n8n-task-runners` Secret. If anything outside the module read the token from there, point it at the new Secret before you upgrade.

**Encryption key Secret.** Chart `2.0` reads only `N8N_ENCRYPTION_KEY` from this Secret. Chart `1.x` also read `N8N_HOST`, `N8N_PORT` and `N8N_PROTOCOL`. The module-managed Secret keeps all four keys. If you use `n8n_encryption_key_secret_ref`, keep the three extra keys in your Secret until you no longer need to roll back to chart `1.x`. Without them, a chart `1.x` main or webhook pod that starts during the upgrade or after a rollback stays in `CreateContainerConfigError`.

`n8n_license_cert_secret_ref` and `n8n_extra_ca_pem` need no change.

### Worker pools

`n8n_worker_pools` cannot be deployed on chart `2.0.0`. It needs a chart `2.x` `preview.workerpools.*` build, or `n8n_worker_pools_chart_verified = true` with a private chart that renders `queueMode.workerGroups`. No such `2.x` preview build exists yet. A pool's `extra_env` does not reach its pods until one does. See [`examples/worker-pools`](../examples/worker-pools/README.md).

### Chart defaults that change

The module does not set these, so the chart's new defaults apply:

- Worker probes are HTTP checks on `/healthz` and `/healthz/readiness`, port `5678`, with a startup probe. Chart `1.x` used an exec probe.
- `webhook.timeout` is removed.

### During the rollout

Old chart `1.16.0` pods keep running beside new ones until the rollout finishes. The upgrade removes ConfigMap keys and the `n8n-task-runners` Secret that old pods read. An old pod that restarts in that window can stay in `CreateContainerConfigError` until the rollout completes.

## Earlier chart versions

This module version rejects chart `1.x`. For chart-to-chart notes from `1.11.0` to `1.16.0`, see the [0.6.0 version of this page](https://github.com/n8n-io/terraform-aws-n8n/blob/0.6.0/docs/upgrading-n8n.md).

## Single-main maintenance

With `n8n_main_hpa_min_replicas = 1`, the module runs one main pod without multi-main:

- The main HPA maximum is one, whatever `n8n_main_hpa_max_replicas` says.
- The main Deployment uses `Recreate`. An upgrade stops the old main before it starts the new one.
- The chart renders no main PodDisruptionBudget. A node drain or managed node update can evict the only main.

The editor, REST API and scheduled triggers are down while the main restarts. Plan a maintenance window for upgrades and node maintenance. Missed schedule times may not replay. On `examples/small`, a main restart took about 30 seconds; image pulls and database migrations add to that.

Worker and webhook processor rollouts are unchanged.

**Restart the main** with `kubectl rollout restart deployment/n8n-main -n <namespace>`. Do not delete the pod, and do not scale up a second main by hand. `Recreate` covers Deployment upgrades only, not manual deletion or node failure.

**Move from one main to two or more** in a maintenance window. For a short time two mains run without leader election, and n8n logs `Detected 2 instances claiming leader role`. The license must carry `feat:multipleMainInstances`. If the switch fails, see [Troubleshooting](./troubleshooting.md#single-main-deployment-stuck-with-extra-main-pods-after-a-failed-switch-to-n8n_main_hpa_min_replicas--2). Moving from two or more down to one needs no special handling.

**Change the license tier** in two steps. n8n stores the activated certificate in the database and reads the key only when none is stored. After you change `n8n_license_key`, clear the stored certificate and restart the main:

```bash
kubectl exec -n <namespace> <main-pod> -c n8n-main -- n8n license:clear
kubectl rollout restart deployment/n8n-main -n <namespace>
```

## Rolling back

Restoring the old tags is not enough if the upgrade ran database migrations. Stop n8n, then either run `n8n db:revert` on the current version once per reversible migration, or restore the pre-upgrade database. Check the release notes for irreversible migrations. Then restore the previous chart, application and task runner tags and apply. See n8n's guide to [reverting an upgrade](https://docs.n8n.io/deploy/host-n8n/install-options/install-with-npm/#reverting-an-upgrade).

If the release is stuck in `pending-rollback`, unstick it first. See [Recovery from a stuck `pending-rollback` release](./troubleshooting.md#recovery-from-a-stuck-pending-rollback-release).

### Rolling back from chart 2.x to chart 1.x

This module version rejects chart `1.x`, so you must roll the module back too.

First decide whether the database needs restoring:

- If any n8n 3.x pod started, assume the database changed. n8n 2.x cannot run on it, and `n8n db:revert` does not cover this. Restore the backup.
- If the apply failed before any n8n 3.x pod started, for example on a render error, the database is unchanged. Do not restore: a restore discards everything written since the backup.

To restore the database:

1. Stop every n8n pod, including any n8n 2.x pods a Helm rollback brought back. Autoscalers scale Deployments back up, so stop them first:

   ```bash
   kubectl -n <namespace> annotate scaledobject n8n-worker autoscaling.keda.sh/paused-replicas=0 --overwrite
   kubectl -n <namespace> delete hpa n8n-main n8n-webhook-processor
   kubectl -n <namespace> scale deploy n8n-main n8n-worker n8n-webhook-processor --replicas=0
   ```

   The next apply recreates the HPAs.

2. Restore the backup you took before the upgrade. Use the encryption key the backup was taken with. n8n cannot decrypt stored credentials with any other key.

Then, in every case:

1. Pin the module back to the release you upgraded from (`0.6.0` or earlier), and restore the previous chart, application and task runner tags. Run `terraform init` without `-upgrade`, which can also move your providers.
2. Restore that release's inputs. Remove inputs it does not have, such as `n8n_helm_atomic`, `n8n_pruning_enabled` and `n8n_otel_exporter_otlp_headers_secret_ref`. Its defaults were `n8n_execution_concurrency_limit = 100` and `n8n_worker_concurrency = 10`.
3. If you use `n8n_encryption_key_secret_ref`, make sure your Secret carries `N8N_HOST`, `N8N_PORT` and `N8N_PROTOCOL` as well as `N8N_ENCRYPTION_KEY`.
4. Run `terraform plan`, review it, and apply.
5. If you paused the worker ScaledObject, unpause it. Helm does not remove the annotation, and the workers stay at 0 until you do:

   ```bash
   kubectl -n <namespace> annotate scaledobject n8n-worker autoscaling.keda.sh/paused-replicas-
   ```

A `helm rollback` alone restores the chart `1.x` pods but leaves Terraform targeting chart `2.x`. The next `terraform apply` upgrades again.
