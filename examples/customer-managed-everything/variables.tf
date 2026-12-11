variable "aws_region" {
  description = "AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1)."
  type        = string
  default     = "us-east-1"
  nullable    = false
}

variable "cluster_name" {
  description = "Name for the EKS cluster. Keep to 14 characters or fewer: the module derives an ElastiCache cluster ID of `<cluster_name>-redis`, and AWS caps ElastiCache IDs at 20 chars."
  type        = string
  default     = "n8n-cluster"
  nullable    = false

  # Lower bound included: empty passes a bare "<= 14" check and then makes
  # every identifier this example derives from it malformed, so the failure
  # would land mid-apply on AWS's naming rules instead of here.
  validation {
    condition     = length(var.cluster_name) >= 1 && length(var.cluster_name) <= 14
    error_message = "cluster_name must be 1-14 characters."
  }
}

variable "n8n_domain" {
  description = "Fully-qualified domain name for n8n (e.g. n8n.example.com). The parent zone must be hosted in Route53 (pass its ID via route53_zone_id)."
  type        = string
}

variable "route53_zone_id" {
  description = "Route53 hosted zone ID for the parent of n8n_domain (e.g. the zone for example.com if n8n_domain = n8n.example.com). The module creates the ACM certificate and validation records inside this zone; this example's own dns.tf creates the alias A-record, since create_ingress = false means the module owns no load balancer to point one at."
  type        = string
}

variable "n8n_license_key" {
  description = "n8n license activation key. Requires Enterprise with feat:multipleMainInstances by default; Business is supported with n8n_main_hpa_min_replicas = 1. Get one at https://n8n.io/pricing"
  type        = string
  sensitive   = true
}

variable "n8n_main_hpa_min_replicas" {
  description = "Minimum (and therefore default) replica count for n8n main pods, passed straight through to the module's own n8n_main_hpa_min_replicas. Leave null (the default) to use the module's default of 2 (multi-main, needs an Enterprise/Startup license carrying feat:multipleMainInstances). Set to 1 to run a single main pod in plain queue mode instead, which only needs a Business-tier license: n8n's multi-main leader-election gate never engages at 1 replica."
  type        = number
  default     = null
}

variable "n8n_image_repository" {
  description = "Container image repository for the n8n application, without a tag (e.g. \"123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n\"). Leave null to use the Helm chart's own repository (docker.n8n.io/n8nio/n8n). Set this to run a custom image, for example one with community packages baked in so they are not reinstalled on every pod boot. The image must be pullable by the node group's IAM role (ECR in the same account is) or be public, otherwise name a dockerconfigjson secret in n8n_image_pull_secrets, and n8n_task_runner_image_tag usually has to be set alongside it."
  type        = string
  default     = null

  validation {
    # Keep this pattern in sync with local.image_repository_regex in the
    # module root's locals.tf; the grammar is duplicated in every example.
    condition     = var.n8n_image_repository == null ? true : can(regex("^(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*|\\[[0-9A-Fa-f:]+\\])(?::[0-9]+)?/)?[a-z0-9]+(?:(?:__|[._]|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:__|[._]|-+)[a-z0-9]+)*)*$", var.n8n_image_repository))
    error_message = "n8n_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8n\", \"n8nio/n8n\", \"[2001:db8::1]:5000/n8n\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default (docker.n8n.io/n8nio/n8n)."
  }

  validation {
    condition     = var.n8n_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_image_repository))[0]))
    error_message = "n8n_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_image_tag instead."
  }

  validation {
    # Docker limits the repository path, after normalization, to 255
    # characters: the registry host does not count, and a single-component
    # Docker Hub name counts an implicit "library/" prefix. Keep in sync with
    # the module root's variables.tf.
    condition = var.n8n_image_repository == null ? true : length(join("", [
      can(regex("^(?:(?:docker\\.io|index\\.docker\\.io)/)?[^/]+$", var.n8n_image_repository)) ? "library/" : "",
      can(regex("^(?:localhost|[^/_]*[.:A-Z][^/_]*)/", var.n8n_image_repository)) ? regex("(?s)^[^/]+/(.*)$", var.n8n_image_repository)[0] : var.n8n_image_repository,
    ])) <= 255
    error_message = "n8n_image_repository's repository path must be 255 characters or fewer, Docker's limit. The path is measured without the registry host, and a single-component Docker Hub name counts its implicit \"library/\" prefix."
  }
}

variable "n8n_image_pull_secrets" {
  description = "Names of existing Kubernetes secrets of type kubernetes.io/dockerconfigjson, in the n8n namespace, that the pods authenticate to their image registry with. Leave empty (the default) unless n8n_image_repository points somewhere the node group's IAM role cannot already reach: a public registry and an ECR repository in this account both pull without credentials. Setting it hands ownership of the n8n ServiceAccount from the Helm chart to the module, which is how the module delivers the secrets to the pods, rather than through the chart's own top-level imagePullSecrets value, which the module leaves unset. Create and rotate the secrets yourself; the module takes names, not credentials, so none of them land in Terraform state. Cross-account ECR is the exception and should not use this: its authorization tokens expire after 12 hours, so add the node group role to the source repository's policy instead."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for name in var.n8n_image_pull_secrets :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", name))
    ])
    error_message = "Every n8n_image_pull_secrets entry must be a DNS-1123 subdomain, which is what Kubernetes requires of a secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric, with no empty label (e.g. \"ecr-cross-account\"). Pass the secret's name, not its contents."
  }

  validation {
    condition = alltrue([
      for name in var.n8n_image_pull_secrets : length(name) <= 253
    ])
    error_message = "Every n8n_image_pull_secrets entry must be 253 characters or fewer, the Kubernetes limit on a secret name."
  }

  validation {
    condition = alltrue([
      for name in var.n8n_image_pull_secrets :
      alltrue([for label in split(".", name) : length(label) <= 63])
    ])
    error_message = "Every n8n_image_pull_secrets entry must have each dot-separated label 63 characters or fewer, the Kubernetes limit on a single DNS label."
  }

  validation {
    condition     = length(distinct(var.n8n_image_pull_secrets)) == length(var.n8n_image_pull_secrets)
    error_message = "n8n_image_pull_secrets must not repeat a secret name. Listing one twice adds nothing, since the kubelet tries each entry once."
  }
}

variable "n8n_image_tag" {
  description = "n8n application image tag to deploy (e.g. \"3.4.1\"). Leave null to use the selected Helm chart's default (its appVersion: an n8n 3.x release on every released chart 2.x). Chart 2.x needs n8n 3.x: the module rejects a tag below 3.0 at plan, so an install on n8n 2.x moves to n8n 3.x rather than pinning its current version. That move is one-way: n8n 3.0 changes the database on first start, so a rollback needs a database restore. Within n8n 3.x, pin the running version before a chart upgrade to avoid a downgrade. See the [upgrade guide](../../docs/upgrading-n8n.md#moving-from-chart-1160-to-200)."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_image_tag))
    error_message = "n8n_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"1.2.3\", \"1.2.3-alpine\"). Set to null to use the selected chart's default."
  }
}

variable "n8n_task_runner_image_tag" {
  description = "Image tag for the task runner sidecar (`n8nio/runners`). Leave null to inherit the n8n application image's tag, which is correct as long as that tag is a published n8n version. Set it to the underlying n8n version when running a custom image whose tag is not one (e.g. n8n_image_tag = \"3.4.1-mypackages\" together with n8n_task_runner_image_tag = \"3.4.1\"); otherwise the sidecar image cannot be pulled and every pod carrying a runner stays in ImagePullBackOff (workers only, in the queue mode this module always runs)."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_task_runner_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_task_runner_image_tag))
    error_message = "n8n_task_runner_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"3.4.1\"). Set to null to inherit the n8n application image's tag."
  }
}

variable "n8n_task_runner_image_repository" {
  description = "Container image repository for the task runner sidecar (n8nio/runners), without a tag or digest (e.g. \"123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-runners\"). Leave null to use the Helm chart's own repository (n8nio/runners). Set alongside n8n_image_repository when mirroring both images into the same private registry; the two are independent. Use n8n_task_runner_image_tag for the runner tag. Private-registry pull access is granted the same way as n8n_image_repository, through n8n_image_pull_secrets on the module-managed ServiceAccount."
  type        = string
  default     = null

  validation {
    # Keep this pattern in sync with local.image_repository_regex in the
    # module root's locals.tf; the grammar is duplicated in every example.
    condition     = var.n8n_task_runner_image_repository == null ? true : can(regex("^(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*|\\[[0-9A-Fa-f:]+\\])(?::[0-9]+)?/)?[a-z0-9]+(?:(?:__|[._]|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:__|[._]|-+)[a-z0-9]+)*)*$", var.n8n_task_runner_image_repository))
    error_message = "n8n_task_runner_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8n-runners\", \"registry.internal:5000/runners\", \"n8nio/runners\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default repository (n8nio/runners)."
  }

  validation {
    condition     = var.n8n_task_runner_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_task_runner_image_repository))[0]))
    error_message = "n8n_task_runner_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_task_runner_image_tag instead."
  }

  validation {
    # Docker limits the repository path, after normalization, to 255
    # characters: the registry host does not count, and a single-component
    # Docker Hub name counts an implicit "library/" prefix. Keep in sync with
    # the module root's variables.tf.
    condition = var.n8n_task_runner_image_repository == null ? true : length(join("", [
      can(regex("^(?:(?:docker\\.io|index\\.docker\\.io)/)?[^/]+$", var.n8n_task_runner_image_repository)) ? "library/" : "",
      can(regex("^(?:localhost|[^/_]*[.:A-Z][^/_]*)/", var.n8n_task_runner_image_repository)) ? regex("(?s)^[^/]+/(.*)$", var.n8n_task_runner_image_repository)[0] : var.n8n_task_runner_image_repository,
    ])) <= 255
    error_message = "n8n_task_runner_image_repository's repository path must be 255 characters or fewer, Docker's limit. The path is measured without the registry host, and a single-component Docker Hub name counts its implicit \"library/\" prefix."
  }
}

variable "n8n_custom_extensions_path" {
  description = "Absolute path inside the n8n container that n8n scans for custom nodes at startup (e.g. \"/opt/n8n-nodes\"). Maps to N8N_CUSTOM_EXTENSIONS, and is set on main, worker and webhook processor pods alike. Set this alongside n8n_image_repository when the custom image bakes community packages in: since n8n 1.0 the loader no longer reads the image's global node_modules, so a plain npm install into the image is never scanned and the packages ship but never load. Nodes found here register under the package name CUSTOM, so a node installed from npm as n8n-nodes-example.myNode becomes CUSTOM.myNode and existing workflows referencing the npm-qualified type will not resolve. Leave null (the default) to omit the env var."
  type        = string
  default     = null

  # Keep these validations in sync with the module root's variables.tf; they
  # are duplicated in every example.
  validation {
    condition     = var.n8n_custom_extensions_path == null ? true : can(regex("^/[^[:space:];]*$", var.n8n_custom_extensions_path))
    error_message = "n8n_custom_extensions_path must be an absolute container path with no whitespace and no semicolon (e.g. \"/opt/n8n-nodes\"). n8n splits N8N_CUSTOM_EXTENSIONS on \";\", so a semicolon here would be parsed as two directories and silently drop all but the last."
  }

  validation {
    condition     = var.n8n_custom_extensions_path == null ? true : !can(regex("//|/\\.\\.?(/|$)", var.n8n_custom_extensions_path))
    error_message = "n8n_custom_extensions_path must be a canonical path: no repeated slashes and no \".\" or \"..\" components (e.g. \"/opt/n8n-nodes\"). Those spellings resolve to the same directory inside the container but would slip past the /home/node/.n8n shadowing check."
  }

  validation {
    condition     = var.n8n_custom_extensions_path == null ? true : (var.n8n_custom_extensions_path == "/" || !endswith(var.n8n_custom_extensions_path, "/"))
    error_message = "n8n_custom_extensions_path must not end in a trailing slash (e.g. \"/opt/n8n-nodes\", not \"/opt/n8n-nodes/\"). Same reason as the canonical-path rule above: the two spellings are the same directory to the container but different strings to the coverage check in n8n.tf, which compares this path against n8n_extra_volume_mounts entries literally."
  }

  validation {
    condition = var.n8n_custom_extensions_path == null ? true : !(
      var.n8n_custom_extensions_path == "/home/node/.n8n" ||
      startswith(var.n8n_custom_extensions_path, "/home/node/.n8n/")
    )
    error_message = "n8n_custom_extensions_path must not be inside /home/node/.n8n. The chart mounts an emptyDir there on main pods, which hides whatever the image baked in, so the nodes would load on workers and webhook processors but not on mains. Use a path outside it, for example /opt/n8n-nodes."
  }
}

variable "n8n_additional_domains" {
  description = "Extra hostnames n8n should answer on, beyond n8n_domain. Each is added to the module-issued ACM certificate as a subject alternative name. Leave empty for a single hostname: this example's own ingress.tf routes one hostname only, so an entry here would be issued a certificate name with no Ingress rule serving it."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "n8n_execution_data_storage_mode" {
  description = "Where n8n stores the data of each new execution. Passed to the module's n8n_execution_data_storage_mode. \"database\" keeps execution data in PostgreSQL; \"s3\" offloads it to the S3 bucket the module already creates for binary data. Requires n8n >= 2.27 (pin n8n_image_tag accordingly) and an Enterprise license carrying the feat:executionDataS3 entitlement, which is not the same one binary data offload uses. There is no backfill: existing executions stay readable where they were written."
  type        = string
  default     = "database"
  nullable    = false

  validation {
    condition     = contains(["database", "s3"], var.n8n_execution_data_storage_mode)
    error_message = "n8n_execution_data_storage_mode must be either \"database\" or \"s3\"."
  }
}

variable "aws_partner_attribution_tag" {
  description = "Value of the aws-apn-id tag added to every taggable AWS resource this example and the module create, so AWS Partner Revenue Measurement attributes their spend to n8n. Passed to the module's aws_partner_attribution_tag and merged into this example's own tags, which is how the VPC, NAT gateway and any stand-in infrastructure get it. This input owns the tag: an aws-apn-id key in tags is ignored. Set to an empty string to remove the tag from resources Terraform manages and stop new load balancers and volumes receiving it; EBS volumes that already exist keep it. Keep the default and validation in sync with the module root's variables.tf."
  type        = string
  default     = "pc:26au7o6cdeh7fqdt376h9m9xk"
  nullable    = false

  validation {
    condition     = can(regex("^(|pc:[a-z0-9]{1,253})$", var.aws_partner_attribution_tag))
    error_message = "aws_partner_attribution_tag must be empty, or an AWS Marketplace product code such as pc:abc123."
  }
}

variable "tags" {
  description = "Additional AWS tags to apply to every resource this example creates."
  type        = map(string)
  default     = {}
  nullable    = false
}

# ── Customer-managed EKS cluster stand-in ────────────────────────────────────
# Same variables, same defaults, as examples/customer-managed-cluster. See
# that example's README for the full reasoning behind each default.

variable "kubernetes_version" {
  description = "Kubernetes version for the stand-in cluster this example creates, and the value passed to the module's own kubernetes_version input (which the module uses only to warn if it does not match the existing cluster's actual version on the create_eks = false path). Matches the module's own default so the two agree with no extra configuration."
  type        = string
  default     = "1.35"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must be a MAJOR.MINOR version string (e.g. \"1.35\")."
  }
}

variable "customer_managed_node_instance_type" {
  description = "EC2 instance type for the stand-in cluster's node group. Matches the module's own node_instance_type default (t3.xlarge), not a cheaper demo size: the module's own variable description warns that a full multi-main n8n workload (main x2, worker x2, webhook x2 pods at minimum replicas) needs at least this much headroom for HPA to have room to scale."
  type        = string
  default     = "t3.xlarge"
  nullable    = false

  # Mirrors the module's own node_instance_type validation. These four inputs
  # feed aws_eks_node_group.customer_managed directly rather than going through
  # module "n8n", so nothing else in this configuration checks them.
  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*\\.[a-z0-9]+(-[a-z0-9]+)*$", var.customer_managed_node_instance_type))
    error_message = "customer_managed_node_instance_type must be a valid EC2 instance type (e.g. t3.xlarge, m5.large)."
  }
}

variable "customer_managed_node_desired" {
  description = "Initial number of worker nodes in the stand-in node group. Matches examples/small's implicit sizing (the module's own node_desired default). Only applies at creation: the node group's desired_size ignores changes afterward so the Cluster Autoscaler this example installs directly (via module.controllers) can own it without fighting plans/applies."
  type        = number
  default     = 3
  nullable    = false

  validation {
    condition     = var.customer_managed_node_desired == floor(var.customer_managed_node_desired) && var.customer_managed_node_desired >= var.customer_managed_node_min && var.customer_managed_node_desired <= var.customer_managed_node_max
    error_message = "customer_managed_node_desired must be a whole number of nodes within [customer_managed_node_min, customer_managed_node_max]. AWS rejects a managed node group whose desiredSize sits outside its own scaling bounds, and because desired_size only applies at creation, getting it wrong fails the first apply rather than a later one."
  }
}

variable "customer_managed_node_min" {
  description = "Minimum number of worker nodes in the stand-in node group. Matches examples/small's implicit sizing (the module's own node_min default)."
  type        = number
  default     = 3
  nullable    = false

  validation {
    condition     = var.customer_managed_node_min == floor(var.customer_managed_node_min) && var.customer_managed_node_min >= 1
    error_message = "customer_managed_node_min must be a whole number of nodes, 1 or greater."
  }
}

variable "customer_managed_node_max" {
  description = "Maximum number of worker nodes the Cluster Autoscaler can scale the stand-in node group to. Matches examples/small's implicit sizing (the module's own node_max default)."
  type        = number
  default     = 6
  nullable    = false

  validation {
    condition     = var.customer_managed_node_max == floor(var.customer_managed_node_max) && var.customer_managed_node_max >= var.customer_managed_node_min
    error_message = "customer_managed_node_max must be a whole number of nodes, and at least customer_managed_node_min."
  }
}

# ── Customer-managed RDS stand-in ────────────────────────────────────────────
# Describes the aws_db_instance this example creates to play the part of a
# customer's already-existing database. In a real deployment this section
# would not exist here at all: the database would already be running, and
# you would only need its endpoint and password to fill in the module's
# db_host / db_password inputs directly. See "Adapting to your real
# infrastructure" in this example's README.

variable "customer_managed_db_instance_class" {
  description = "RDS instance class for the stand-in database this example creates. Matches the module's own db_instance_class default (db.t3.small); a real customer-managed database would be sized for its own workload."
  type        = string
  default     = "db.t3.small"
  nullable    = false
}

variable "customer_managed_db_engine_version" {
  description = "PostgreSQL engine version for the stand-in database this example creates. Matches the module's own db_engine_version default."
  type        = string
  default     = "18.6"
  nullable    = false
}

variable "customer_managed_db_password" {
  description = "Master password for the stand-in database this example creates. Deliberately a plain variable, not a generated random_password: this value is wired both into the stand-in's own password argument and into the module's db_password, and a fresh random_password.result is unknown until apply, which this example's Redis stand-in already ran into once (see customer_managed_redis_auth_token below and examples/customer-managed-redis's README for the full explanation of why that breaks a plan). A real customer-managed database's password is already a known secret the caller holds, not something Terraform generates in the same apply. The default below is fine for a disposable demo stack; generate and manage your own for anything that outlives one terraform destroy."
  type        = string
  sensitive   = true
  default     = "customer-managed-demo-db-password-change-me-1234"
  nullable    = false

  validation {
    condition     = length(var.customer_managed_db_password) >= 8
    error_message = "customer_managed_db_password must be at least 8 characters, the RDS PostgreSQL master password minimum."
  }

  # RDS bans four characters outright in a master password. Caught here rather
  # than at apply, where it surfaces as a CreateDBInstance failure after the
  # rest of the stack has already been planned.
  validation {
    condition     = !can(regex("[/\"@ ]", var.customer_managed_db_password))
    error_message = "customer_managed_db_password must not contain a forward slash, a double quote, an at sign, or a space. RDS rejects all four in a PostgreSQL master password."
  }
}

# ── Customer-managed Redis stand-in ──────────────────────────────────────────
# Same variables, same defaults and same reasoning, as
# examples/customer-managed-redis. See that example's README for the full
# writeup of why the AUTH token is a plain variable rather than a generated
# secret.

variable "customer_managed_redis_node_type" {
  description = "ElastiCache node type for the stand-in replication group this example creates. cache.t3.micro is the cheapest node type that supports encryption in transit; a real customer-managed Redis would be sized for its own workload, not this example's."
  type        = string
  default     = "cache.t3.micro"
  nullable    = false
}

variable "customer_managed_redis_auth_token" {
  description = "AUTH token for the stand-in replication group this example creates. Deliberately a plain variable, not a generated random_password: a real customer-managed Redis's AUTH token is already a known secret the caller holds, not something Terraform generates in the same apply. That distinction is load-bearing here, not stylistic: this value is wired both into the stand-in's own auth_token argument and into the module's redis_auth_token, and the module gates a resource count on whether redis_auth_token is null. A count expression can never depend on a value unknown until apply, which a fresh random_password.result always is on its first create; wiring one in here would break terraform apply for every user of this example, not just its tests. The default below is fine for a disposable demo stack; generate and manage your own token for anything that outlives one terraform destroy. Must satisfy ElastiCache's AUTH constraints: 16-128 printable characters, and the only permitted non-alphanumerics are ! & # $ ^ < > -. https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/auth.html"
  type        = string
  sensitive   = true
  default     = "customer-managed-demo-auth-token-change-me-1234"
  nullable    = false

  validation {
    condition     = length(var.customer_managed_redis_auth_token) >= 16 && length(var.customer_managed_redis_auth_token) <= 128
    error_message = "customer_managed_redis_auth_token must be 16-128 characters, the ElastiCache AUTH token length constraint."
  }

  # The character set matters as much as the length, and only this validation
  # catches it at plan time. ElastiCache rejects anything else while creating
  # the replication group, which is late: by then the plan has already staged
  # the VPC, the EKS cluster and everything else this example stands up, and
  # the apply fails on the one resource the example exists to demonstrate.
  validation {
    condition     = can(regex("^[A-Za-z0-9!&#$^<>-]+$", var.customer_managed_redis_auth_token))
    error_message = "customer_managed_redis_auth_token must contain only alphanumerics and the characters ! & # $ ^ < > - (the ElastiCache AUTH token character set). Common choices such as _ @ + / % = are rejected by AWS at create time. https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/auth.html"
  }
}

# ── Customer-managed S3 bucket stand-in ──────────────────────────────────────
# Same variable, same default and same reasoning, as
# examples/customer-managed-s3.

variable "customer_managed_s3_force_destroy" {
  description = "Whether the stand-in bucket this example creates can be destroyed while it still holds objects. true here only so `terraform destroy` doesn't fail on a demo bucket; a real customer-managed bucket's lifecycle, including whether it can be force-destroyed, is that bucket owner's decision, not this module's or this example's."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_extra_ca_pem" {
  description = "Passed to the module's n8n_extra_ca_pem: PEM CA certificate(s) trusted by the main, worker and webhook-processor pods for outbound TLS, for a TLS-inspecting egress proxy or a private CA; task-runner sidecars are not covered. Certificates only, never a private key. Leave null (the default) to add none. See [TLS proxy guide](../../docs/tls-proxy.md)."
  type        = string
  default     = null
}

variable "n8n_proxy_hops" {
  description = "Passed to the module's n8n_proxy_hops: number of proxies in front of n8n that add an X-Forwarded-For entry (this example's own ALB, create_ingress = false, counts as 1; an additional proxy or WAF that adds its own entry makes 2). At any hop count of 1 or more, a caller that bypasses the declared proxy chain can forge X-Forwarded-For and spoof its client IP, including an in-cluster caller that reaches the n8n Services directly. When a proxy sits in front of the ALB, restrict the ALB to that proxy's egress addresses with an inbound-cidrs annotation on the Ingress in ingress.tf, and keep in-cluster callers off the n8n Services. Leave null (the default) to use the module's default of 1. See [TLS proxy guide](../../docs/tls-proxy.md)."
  type        = number
  default     = null
}

variable "n8n_extra_env" {
  description = "Passed to the module's n8n_extra_env: extra environment variables for the n8n containers on every role (main, worker, webhook processor), not the task runner sidecars, e.g. HTTP_PROXY, HTTPS_PROXY and NO_PROXY for an egress proxy. The module rejects names it manages. Values are stored in plaintext in Terraform state and the Helm release, so never embed credentials in a proxy URL (http://user:pass@proxy). See [TLS proxy guide](../../docs/tls-proxy.md)."
  type = list(object({
    name  = string
    value = string
  }))
  default = []
}
