variable "aws_region" {
  description = "AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1)."
  type        = string
  default     = "us-east-1"
  nullable    = false
}

variable "cluster_name" {
  description = "Name for the EKS cluster. 14 characters or fewer, using only lowercase letters, digits and hyphens. Passed to the module's cluster_name."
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
  description = "Route 53 hosted zone ID for the parent of n8n_domain. The module creates the ACM certificate and its validation records in this zone. This example's dns.tf creates the alias record."
  type        = string
}

variable "n8n_license_key" {
  description = "n8n license activation key. Requires Enterprise with feat:multipleMainInstances by default; Business is supported with n8n_main_hpa_min_replicas = 1. Get one at https://n8n.io/pricing"
  type        = string
  sensitive   = true
}

variable "n8n_main_hpa_min_replicas" {
  description = "Minimum number of n8n main pods. Passed to the module's n8n_main_hpa_min_replicas. Null means the module's default of 2, which needs an Enterprise license. 1 runs on a Business license. See docs/license.md in the module repository."
  type        = number
  default     = null
}

variable "n8n_image_repository" {
  description = "Image repository for n8n, without a tag. Passed to the module's n8n_image_repository. Leave null for the chart's default. A custom image usually needs n8n_task_runner_image_tag set too. See docs/custom-images.md in the module repository."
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
  description = "Names of existing kubernetes.io/dockerconfigjson Secrets in the n8n namespace, for a private registry. Passed to the module's n8n_image_pull_secrets. Not needed for a public registry or ECR in the same account. See docs/custom-images.md in the module repository."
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
  description = "n8n image tag (e.g. \"3.4.1\"). Passed to the module's n8n_image_tag. Leave null for the chart's default. Must be n8n 3.x. Moving from n8n 2.x is one-way. See docs/upgrading-n8n.md in the module repository."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_image_tag))
    error_message = "n8n_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"1.2.3\", \"1.2.3-alpine\"). Set to null to use the selected chart's default."
  }
}

variable "n8n_task_runner_image_tag" {
  description = "Image tag for the task runner sidecar. Passed to the module's n8n_task_runner_image_tag. Leave null to use the n8n image tag. With a custom n8n_image_tag, set it to the n8n version the image is built on."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_task_runner_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_task_runner_image_tag))
    error_message = "n8n_task_runner_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"3.4.1\"). Set to null to inherit the n8n application image's tag."
  }
}

variable "n8n_task_runner_image_repository" {
  description = "Image repository for the task runner sidecar, without a tag. Passed to the module's n8n_task_runner_image_repository. Leave null for the chart's default. Pull access works as for n8n_image_repository."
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
  description = "Absolute path in the n8n container that n8n scans for custom nodes (e.g. \"/opt/n8n-nodes\"). Passed to the module's n8n_custom_extensions_path. Set it when a custom image bakes community packages in. See docs/custom-images.md in the module repository."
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
  description = "Extra hostnames for n8n, beyond n8n_domain. Each is added to the module-issued certificate. Leave empty: this example's ingress.tf routes one hostname only."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "n8n_execution_data_storage_mode" {
  description = "Where n8n stores execution data: \"database\" or \"s3\". Passed to the module's n8n_execution_data_storage_mode. \"s3\" needs an Enterprise license with the feat:executionDataS3 entitlement, and existing executions are not moved. See docs/execution-data-s3.md in the module repository."
  type        = string
  default     = "database"
  nullable    = false

  validation {
    condition     = contains(["database", "s3"], var.n8n_execution_data_storage_mode)
    error_message = "n8n_execution_data_storage_mode must be either \"database\" or \"s3\"."
  }
}

variable "aws_partner_attribution_tag" {
  description = "Value of the aws-apn-id tag on every taggable resource this example and the module create. Passed to the module's aws_partner_attribution_tag. Set to an empty string to remove the tag. See docs/partner-attribution-tag.md in the module repository."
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
  description = "Kubernetes version of the stand-in cluster. Also passed to the module's kubernetes_version, which warns if it differs from the existing cluster's version."
  type        = string
  default     = "1.35"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must be a MAJOR.MINOR version string (e.g. \"1.35\")."
  }
}

variable "customer_managed_node_instance_type" {
  description = "EC2 instance type for the stand-in cluster's node group. The default matches the module's node_instance_type default, which leaves room for n8n to scale."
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
  description = "Initial number of nodes in the stand-in node group. Only applies at creation. The Cluster Autoscaler changes it afterwards."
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
  description = "Master password for the stand-in database, also passed to the module's db_password. The default is for a disposable demo only. Set your own for anything you keep."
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
  description = "ElastiCache node type for the stand-in replication group. cache.t3.micro is the cheapest type that supports encryption in transit."
  type        = string
  default     = "cache.t3.micro"
  nullable    = false
}

variable "customer_managed_redis_auth_token" {
  description = "AUTH token for the stand-in replication group, also passed to the module's redis_auth_token. 16 to 128 printable characters; the only symbols allowed are ! & # $ ^ < > -. The default is for a disposable demo only. Set your own for anything you keep."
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
  description = "Whether terraform destroy can delete the stand-in bucket while it holds objects. true so that a demo teardown does not fail."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_extra_ca_pem" {
  description = "PEM CA certificates the n8n pods trust for outbound TLS, for a TLS-inspecting proxy or a private CA. Passed to the module's n8n_extra_ca_pem. Certificates only, never a private key. See docs/tls-proxy.md in the module repository."
  type        = string
  default     = null
}

variable "n8n_proxy_hops" {
  description = "Number of proxies in front of n8n that add an X-Forwarded-For entry. Passed to the module's n8n_proxy_hops. Leave null for the module's default of 1, the load balancer alone. See docs/tls-proxy.md in the module repository."
  type        = number
  default     = null
}

variable "n8n_extra_env" {
  description = "Extra environment variables for the n8n containers, such as HTTP_PROXY. Passed to the module's n8n_extra_env. Values are stored in plaintext in Terraform state, so never put credentials in them. See docs/tls-proxy.md in the module repository."
  type = list(object({
    name  = string
    value = string
  }))
  default = []
}
