variable "aws_region" {
  description = "AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1)."
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "Name for the EKS cluster. 14 characters or fewer, using only lowercase letters, digits and hyphens. Passed to the module's cluster_name."
  type        = string
  default     = "n8n-cluster"

  validation {
    condition     = length(var.cluster_name) <= 14
    error_message = "cluster_name must be 14 characters or fewer."
  }
}

variable "n8n_domain" {
  description = "Fully-qualified domain name for the n8n editor and REST API (e.g. n8n.example.com). The internal ALB serves it, so it is reachable only from inside the VPC or over VPN. The parent zone must be in Route 53."
  type        = string
}

variable "webhook_subdomain" {
  description = "Label prepended to n8n_domain to form the public webhook hostname. With the default and n8n_domain = n8n.example.com, webhooks are served from hooks.n8n.example.com."
  type        = string
  default     = "hooks"

  validation {
    condition     = length(var.webhook_subdomain) <= 63 && can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", var.webhook_subdomain))
    error_message = "webhook_subdomain must be a single lowercase DNS label of 63 characters or fewer: letters, digits and hyphens, not starting or ending with a hyphen."
  }
}

variable "route53_zone_id" {
  description = "Route 53 hosted zone ID for the parent of n8n_domain. The module issues the certificate for both hostnames and validates it in this zone. This example creates both alias records."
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
    # Docker's own reference grammar (distribution/reference), repository half
    # only, with every rule read off docker's exit code rather than inferred.
    # splitDockerDomain treats a first component as a registry host when it has
    # a dot or colon, is localhost, or contains an uppercase letter, so
    # N8NIO/n8n and [2001:db8::1]:5000/n8n are pullable while myorg/N8N is not.
    # Path components must be lowercase but may carry doubled separators
    # (my--repo, my__repo). No label may be empty or end in a hyphen, which
    # rules out a..b, foo-.com, a trailing slash and a doubled slash.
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
    error_message = "n8n_task_runner_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8n-runners\", \"registry.internal:5000/runners\", \"n8nio/runners\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default repository."
  }

  validation {
    condition     = var.n8n_task_runner_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_task_runner_image_repository))[0]))
    error_message = "n8n_task_runner_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_task_runner_image_tag instead (e.g. n8n_task_runner_image_repository = \"myregistry.example.com/n8n-runners\", n8n_task_runner_image_tag = \"3.4.1\")."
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
    # The shadowing check below is a string comparison, so it only holds if the
    # mounted directory has a single spelling. /home/node//.n8n/custom,
    # /home/node/./.n8n/custom and /opt/../home/node/.n8n/custom all resolve
    # inside the mount in the container while slipping past a startswith() on
    # the raw value. Requiring a canonical path is the sound fix: abspath()
    # would normalize against the machine running Terraform rather than the
    # container filesystem, and rewrites separators on Windows.
    condition     = var.n8n_custom_extensions_path == null ? true : !can(regex("//|/\\.\\.?(/|$)", var.n8n_custom_extensions_path))
    error_message = "n8n_custom_extensions_path must be a canonical path: no repeated slashes and no \".\" or \"..\" components (e.g. \"/opt/n8n-nodes\"). Those spellings resolve to the same directory inside the container but would slip past the /home/node/.n8n shadowing check."
  }

  validation {
    condition     = var.n8n_custom_extensions_path == null ? true : (var.n8n_custom_extensions_path == "/" || !endswith(var.n8n_custom_extensions_path, "/"))
    error_message = "n8n_custom_extensions_path must not end in a trailing slash (e.g. \"/opt/n8n-nodes\", not \"/opt/n8n-nodes/\"). Same reason as the canonical-path rule above: the two spellings are the same directory to the container but different strings to the coverage check in n8n.tf, which compares this path against n8n_extra_volume_mounts entries literally."
  }

  validation {
    # The chart mounts the `data` volume (an emptyDir at the chart default) at
    # /home/node/.n8n on the main deployment only, so anything the image baked
    # in under that path is hidden on mains while still present on workers and
    # webhook processors: the nodes would load on some pod types and not others.
    condition = var.n8n_custom_extensions_path == null ? true : !(
      var.n8n_custom_extensions_path == "/home/node/.n8n" ||
      startswith(var.n8n_custom_extensions_path, "/home/node/.n8n/")
    )
    error_message = "n8n_custom_extensions_path must not be inside /home/node/.n8n. The chart mounts an emptyDir there on main pods, which hides whatever the image baked in, so the nodes would load on workers and webhook processors but not on mains. Use a path outside it, for example /opt/n8n-nodes."
  }
}

variable "waf_acl_arn" {
  description = "ARN of a WAFv2 web ACL to attach to the public webhook ALB. Must be regional and in the same region as the ALB. Leave null for none."
  type        = string
  default     = null
}

variable "admin_allowed_cidr_blocks" {
  description = "IPv4 CIDR blocks allowed to reach the internal admin ALB, such as your VPN range. Empty allows any source that can route to the private subnets. It does not restrict the public webhook ALB. See docs/troubleshooting.md in the module repository."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.admin_allowed_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Each entry in admin_allowed_cidr_blocks must be a valid IPv4 CIDR block including the prefix length (e.g. 10.20.0.0/16, 192.168.100.7/32)."
  }

  # Same guard as the module's alb_inbound_cidrs, for the same reason: a CIDR
  # with host bits set passes cidrnetmask, and LBC's own net.ParseCIDR accepts
  # it too and forwards the raw string, so EC2 is the first thing to reject it,
  # when it builds the security group rule. That surfaces as a stuck reconcile
  # after an apply that looked clean.
  validation {
    condition = alltrue([
      for c in var.admin_allowed_cidr_blocks :
      can(cidrnetmask(c)) ? c == "${cidrhost(c, 0)}/${split("/", c)[1]}" : true
    ])
    error_message = "Each entry in admin_allowed_cidr_blocks must be the network address of its block, with no host bits set (10.20.0.0/16, not 10.20.0.5/16). Use /32 for a single address."
  }
}

variable "ssl_policy" {
  description = "TLS negotiation policy for both ALB HTTPS listeners. The default is TLS 1.3 with a 1.2 fallback, which AWS recommends for new deployments. Loosen it only if you must support clients that predate TLS 1.2."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"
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

variable "db_backup_retention_period" {
  description = "Days to retain automated RDS backups. 0 disables backups and point-in-time recovery. Passed to the module's db_backup_retention_period. Leave null for the module's default of 7."
  type        = number
  default     = null
}

variable "db_deletion_protection" {
  description = "Passed to the module's db_deletion_protection. Leave null (the default) to use the module's teardown-friendly default of false."
  type        = bool
  default     = null
}

variable "db_skip_final_snapshot" {
  description = "Passed to the module's db_skip_final_snapshot. Leave null (the default) to use the module's teardown-friendly default of true."
  type        = bool
  default     = null
}

variable "db_final_snapshot_identifier" {
  description = "Passed to the module's db_final_snapshot_identifier. Required when db_skip_final_snapshot is false; must be left null otherwise, or the module rejects the plan."
  type        = string
  default     = null
}

variable "db_delete_automated_backups" {
  description = "Passed to the module's db_delete_automated_backups. Leave null (the default) to use the module's teardown-friendly default of true."
  type        = bool
  default     = null
}

variable "s3_force_destroy" {
  description = "Passed to the module's s3_force_destroy. Leave null (the default) to use the module's teardown-friendly default of true."
  type        = bool
  default     = null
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
}

variable "n8n_extra_ca_pem" {
  description = "PEM CA certificates the n8n pods trust for outbound TLS, for a TLS-inspecting proxy or a private CA. Passed to the module's n8n_extra_ca_pem. Certificates only, never a private key. See docs/tls-proxy.md in the module repository."
  type        = string
  default     = null
}

variable "n8n_proxy_hops" {
  description = "Number of proxies in front of n8n that add an X-Forwarded-For entry. Passed to the module's n8n_proxy_hops. Leave null for the module's default of 1, the load balancer alone. It applies to both of this example's ALBs. A WAF on waf_acl_arn adds no hop. See docs/tls-proxy.md in the module repository."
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
