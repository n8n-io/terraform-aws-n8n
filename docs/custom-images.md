# Custom n8n images

Use a custom image when you need an internal base image, extra system
packages, or community nodes that are present as soon as a pod starts.

Without a custom image, community nodes installed from the n8n UI live on the
pod's ephemeral filesystem. They only survive a reschedule with
`n8n_reinstall_missing_packages = true`, which runs `npm install` on every pod
start and makes rollouts slow and resource heavy.

## Deploy a custom image

```hcl
module "n8n" {
  # ...

  n8n_image_repository = "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n"
  n8n_image_tag        = "3.4.1-mypackages"

  # The n8n version the custom image is built from.
  n8n_task_runner_image_tag = "3.4.1"
}
```

- **Set the repository and the tag separately.** The plan fails if
  `n8n_image_repository` contains a tag or digest. If you set the repository
  without `n8n_image_tag`, the chart's default tag applies (`3.4.1` in chart
  `2.0.0`), and the plan warns that it may not exist in your registry.
- **Set `n8n_task_runner_image_tag` with a custom tag.** Task runners are on
  by default and use the `n8nio/runners` image. The chart gives it the same
  tag as the n8n image, and `n8nio/runners:3.4.1-mypackages` does not exist,
  so the pods that carry runners end in `ImagePullBackOff`. Set the runner tag
  to the n8n version your image is built from. The plan warns when it looks
  missing.
- **To mirror the runner image too**, set `n8n_task_runner_image_repository`.
  It is independent of `n8n_image_repository`. Set
  `n8n_task_runner_image_tag` explicitly alongside it.
- **You own upgrades.** Rebuild the image for each n8n upgrade and security
  patch.

## Give the cluster pull access

| Registry | What to do |
| --- | --- |
| Public, or ECR in the same account | Nothing. The node group role already has `AmazonEC2ContainerRegistryReadOnly`. |
| ECR in another account | Add the node group role to the source repository's policy. Use the `node_group_role_arn` output as the principal. Do not use a pull secret: ECR tokens expire after 12 hours. |
| Private registry with static credentials | Create a `kubernetes.io/dockerconfigjson` Secret in the n8n namespace and put its name in `n8n_image_pull_secrets`. |

`n8n_image_pull_secrets` takes Secret names, not credentials. You create and
rotate the Secrets. They apply to the n8n and task runner images only.

Setting `n8n_image_pull_secrets` changes the n8n ServiceAccount. The module
creates one named `n8n-enterprise-pull` with the secrets attached, and the
pods stop using the chart's `n8n-enterprise`. If your own configuration
refers to the ServiceAccount by name, update it. On a running deployment the
S3 Pod Identity association is replaced during the apply and the pods roll
onto the new account within minutes.

## Bake community nodes into the image

n8n does not load nodes that are installed into the image's global
`node_modules`. Install them into a directory of their own and point
`n8n_custom_extensions_path` at it:

```dockerfile
FROM docker.n8n.io/n8nio/n8n:3.4.1
USER root
RUN mkdir -p /opt/n8n-nodes && cd /opt/n8n-nodes && \
    npm install --omit=dev n8n-nodes-example@1.4.0
USER node
```

```hcl
module "n8n" {
  # ...

  n8n_image_repository       = "123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n"
  n8n_image_tag              = "3.4.1-mypackages"
  n8n_task_runner_image_tag  = "3.4.1"
  n8n_custom_extensions_path = "/opt/n8n-nodes"
}
```

The module sets `N8N_CUSTOM_EXTENSIONS` on main, worker and webhook processor
pods.

Before you rely on it:

- **Keep the path outside `/home/node/.n8n`.** The plan rejects a path under
  it. The chart mounts a volume there on main pods only, which would hide the
  nodes from the editor while workers still run them.
- **Use one directory.** The plan rejects a `;`-separated list, because n8n
  keeps only the last directory in it.
- **Node types are renamed.** n8n registers every node from a custom directory
  under the package name `CUSTOM`. A node that was `n8n-nodes-example.myNode`
  when installed from the UI becomes `CUSTOM.myNode`. Existing workflows that
  use the UI-installed node still open and save, but the node fails with
  `Unrecognized node type` when it runs. n8n has no alias for the old name, so
  you must update the node type in those workflows.
- **The old package shows as failed.** The Community Nodes screen keeps listing
  a package that was installed from the UI and marks it as failed to load,
  even though its nodes are present as `CUSTOM.*`.
- **Leave `n8n_reinstall_missing_packages` at `false`.** With `true`, every
  pod installs the UI-installed packages again at start, and both copies load
  under different names.
- **A wrong path fails silently.** Pods stay `Running` and log nothing if the
  directory is missing or empty. The plan warns when the path is set with no
  custom image and no volume mounted over it.

After the apply, run
[`tests/scripts/verify-custom-image.sh`](../tests/scripts/README.md#custom-image-verification).
It checks that n8n loaded the nodes on main and worker pods and prints the
`CUSTOM.*` names it found.

## Mount the nodes instead of baking them

To change nodes without rebuilding the image, mount the directory with
`n8n_extra_volumes` and `n8n_extra_volume_mounts`:

```hcl
module "n8n" {
  # ...

  n8n_custom_extensions_path = "/opt/n8n-nodes"

  n8n_extra_volumes = [
    {
      name                    = "custom-nodes"
      persistent_volume_claim = { claim_name = "n8n-nodes-efs", read_only = true }
    },
  ]

  n8n_extra_volume_mounts = [
    { name = "custom-nodes", mount_path = "/opt/n8n-nodes" },
  ]
}
```

The volume is mounted in the n8n container of main, worker and webhook
processor pods. The limits in the previous section apply here too.

| Source | Suits | Trade-off |
| --- | --- | --- |
| Custom image | Anything long-lived | The node set is pinned to an image tag and rolls out like any other change. You rebuild for every change. |
| ReadWriteMany claim (EFS) | A full `npm install` that changes often | No rollout needed, but you run a filesystem and Terraform has no record of its contents. |
| ConfigMap or Secret | A few hand-written `.node.js` files | 1 MiB limit, so no `node_modules` tree. |

The module does not expose the chart's `persistence` setting. Its volume is
`ReadWriteOnce` and reaches main pods only, so it cannot share nodes across
the deployment.

## Alternatives that still install at pod start

- **A declared package list.** Set `N8N_COMMUNITY_PACKAGES_MANAGED_BY_ENV` and
  `N8N_COMMUNITY_PACKAGES` through `n8n_extra_env`. n8n installs the listed
  packages on every start, keeps their real names, and makes the Community
  Nodes UI read-only.
- **A private npm mirror.** Set `n8n_community_packages_registry` when the
  cluster cannot reach `registry.npmjs.org`. This needs a license with the
  `COMMUNITY_NODES_CUSTOM_REGISTRY` entitlement. Without it, n8n refuses every
  community package install. If the mirror needs authentication, pass
  `N8N_COMMUNITY_PACKAGES_AUTH_TOKEN` through `n8n_extra_env`. That value is
  stored in plain text in the Helm release and in Terraform state.
