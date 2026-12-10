# ── Common ─────────────────────────────────────────────────────────────────────
# Naming and tagging inputs threaded through every resource this module
# creates, ahead of the product-specific settings below. The analog of the
# friendly_name_prefix/common_tags block HVD modules lead with; ours is named
# and shaped for this module's own resource-naming and tagging needs rather
# than mirroring HVD's variable names, since renaming cluster_name/tags to
# match would be a breaking change with no functional benefit (see #81).

variable "cluster_name" {
  description = "Name for the EKS cluster. Keep to 14 characters or fewer — the module derives an ElastiCache cluster ID of `<cluster_name>-redis`, and AWS caps ElastiCache IDs at 20 chars. While create_s3_bucket = true the name is also embedded in the S3 bucket name `n8n-<cluster_name>-<id>`, which S3 only accepts with lowercase letters, digits, hyphens and periods (a period may not be at either end or next to another period or a hyphen), so anything else is rejected at plan time."
  type        = string
  default     = "n8n-cluster"

  validation {
    condition     = length(var.cluster_name) <= 14
    error_message = "cluster_name must be 14 characters or fewer (ElastiCache cluster ID <cluster_name>-redis must stay <= 20 chars)."
  }

  # The generated S3 bucket name n8n-<cluster_name>-<id> is not validated by the
  # AWS provider at plan time, and S3 rejects uppercase letters, underscores and
  # misplaced periods at apply (InvalidBucketName, checked against the API; see
  # #194). S3 does accept periods, so they are allowed except where S3 rejects
  # them: next to another period or a hyphen. The check runs on the bucket name
  # itself, so a leading or trailing period shows up as a hyphen-period pair.
  # On the default configuration the RDS and ElastiCache identifiers built from
  # the same name are validated by the provider at plan time and reject most of
  # these names first, so this only changes the outcome when the caller supplies
  # the database and Redis. Guarded by the toggle that creates the bucket, so a
  # caller who brings their own keeps every name that works today.
  validation {
    condition = var.create_s3_bucket ? (
      can(regex("^[a-z0-9.-]+$", var.cluster_name)) &&
      !can(regex("\\.\\.|\\.-|-\\.", "n8n-${var.cluster_name}-0"))
    ) : true
    error_message = "cluster_name must use only lowercase letters, digits, hyphens and periods while create_s3_bucket = true, and a period may not be the first or last character or sit next to another period or a hyphen: the generated bucket name n8n-<cluster_name>-<id> is rejected by S3 (InvalidBucketName) otherwise, but only at apply. Use a conforming name, or set create_s3_bucket = false and supply existing_s3_bucket_name."
  }
}

variable "tags" {
  description = "Additional AWS tags to apply to all resources this module creates. Merged on top of the built-in ManagedBy/Project tags."
  type        = map(string)
  default     = {}
}

variable "aws_partner_attribution_tag" {
  description = "Value of the aws-apn-id tag added to every taggable AWS resource the module creates, and to the load balancers and EBS volumes its controllers create. AWS uses it to attribute the resources' spend to n8n as an AWS Partner. Set to \"\" to remove the tag; an aws-apn-id key in tags is ignored, and EBS volumes that already exist keep it. See docs/partner-attribution-tag.md."
  type        = string
  default     = "pc:26au7o6cdeh7fqdt376h9m9xk"
  nullable    = false

  validation {
    condition     = can(regex("^(|pc:[a-z0-9]{1,253})$", var.aws_partner_attribution_tag))
    error_message = "aws_partner_attribution_tag must be empty, or an AWS Marketplace product code such as pc:abc123."
  }
}

variable "namespace" {
  description = "Kubernetes namespace to deploy n8n into. Names the namespace the module creates when create_namespace = true (the default), or the existing namespace the module deploys into when create_namespace = false."
  type        = string
  default     = "n8n"

  validation {
    # DNS-1123 label, which is what Kubernetes requires of a namespace name and
    # what every resource this module creates in it inherits. Checked here
    # rather than left to the API server because the name also reaches the Pod
    # Identity association (s3.tf), where a rejection surfaces as an AWS error
    # that does not mention the namespace at all.
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.namespace)) && length(var.namespace) <= 63
    error_message = "namespace must be a DNS-1123 label, which is what Kubernetes requires of a namespace: 63 characters or fewer, lowercase alphanumerics and hyphens only, starting and ending with an alphanumeric (e.g. \"n8n\", \"n8n-prod\"). Underscores, dots and uppercase are rejected."
  }
}

# ── Foundation inputs ─────────────────────────────────────────────────────────
# Region and the pre-built VPC + ACM certificate the module deploys into.
# Supply these from a VPC module (e.g. terraform-aws-modules/vpc)
# and an aws_acm_certificate_validation resource — see examples/small/.

variable "aws_region" {
  description = "AWS region to deploy into (e.g. us-east-1, eu-west-1, ap-southeast-1). Must match the region the AWS provider is configured for."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.aws_region))
    error_message = "Value must be a valid AWS region (e.g. us-east-1, eu-west-1)."
  }
}

variable "n8n_domain" {
  description = "Fully-qualified domain name for n8n (e.g. n8n.example.com). Must match the CN / SAN on the certificate provided via certificate_arn. Standard DNS limits apply: 253 characters in total, 63 per dot-separated label. When the module issues the certificate (route53_zone_id set) it must also be 64 characters or fewer, the RFC 5280 limit on a certificate's Common Name; put longer names in n8n_additional_domains instead."
  type        = string

  # One or more labels, each starting and ending alphanumeric with hyphens only
  # inside (so no leading/trailing hyphen and no empty label), then an alphabetic
  # TLD. Same label grammar as ACM's RequestCertificate pattern, written without
  # the lookahead RE2 lacks. Length limits are the next block's job.
  validation {
    condition     = can(regex("^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\\.)+[a-zA-Z]{2,}$", var.n8n_domain))
    error_message = "Value must be a valid fully qualified domain name (e.g. n8n.example.com): dot-separated labels of letters, digits and hyphens, no label starting or ending with a hyphen, ending in an alphabetic TLD."
  }

  # DNS limits, not Kubernetes ones: ACM's RequestCertificate pattern enforces
  # both on DomainName and every SAN, and the ALB Ingress host and n8n's own
  # editor.url / webhook.url carry the same limits, so this holds on the
  # BYO-certificate path too. Characters equal octets here because the regex
  # above restricts the value to ASCII.
  validation {
    condition = (
      length(var.n8n_domain) <= 253 &&
      alltrue([for label in split(".", var.n8n_domain) : length(label) <= 63])
    )
    error_message = "n8n_domain must be 253 characters or fewer with every dot-separated label 63 characters or fewer, the DNS limits that ACM, the ALB and n8n's own hostname handling all enforce."
  }
}

variable "n8n_additional_domains" {
  description = "Extra hostnames n8n answers on, beyond n8n_domain. Each is added to the module-issued ACM certificate and, with create_ingress = true, gets an alias record and an Ingress rule. Requires route53_zone_id, and every name must be in that hosted zone. With create_ingress = false, attach the certificate_arn output to your own Ingress. n8n_domain stays the canonical host."
  type        = list(string)
  default     = []

  # Same label grammar as n8n_domain above.
  validation {
    condition     = alltrue([for d in var.n8n_additional_domains : can(regex("^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\\.)+[a-zA-Z]{2,}$", d))])
    error_message = "Every entry must be a valid fully qualified domain name (e.g. hooks.example.com): dot-separated labels of letters, digits and hyphens, no label starting or ending with a hyphen, ending in an alphabetic TLD."
  }

  # Same DNS length limits as n8n_domain above; every entry here becomes a
  # certificate SAN and is subject to the identical ACM/ALB constraints.
  validation {
    condition = alltrue([
      for d in var.n8n_additional_domains :
      length(d) <= 253 && alltrue([for label in split(".", d) : length(label) <= 63])
    ])
    error_message = "Every entry must be 253 characters or fewer with every dot-separated label 63 characters or fewer, the DNS limits that ACM, the ALB and n8n's own hostname handling all enforce."
  }

  validation {
    condition     = !contains(var.n8n_additional_domains, var.n8n_domain)
    error_message = "n8n_domain must not be repeated in n8n_additional_domains; it is always included on the certificate."
  }

  validation {
    condition     = length(distinct(var.n8n_additional_domains)) == length(var.n8n_additional_domains)
    error_message = "n8n_additional_domains must not contain duplicates."
  }

  # ACM's default quota is 10 names per certificate, the primary domain
  # included, so 9 is the most that can be added here.
  validation {
    condition     = length(var.n8n_additional_domains) <= 9
    error_message = "At most 9 additional domains are supported (ACM allows 10 names per certificate including n8n_domain)."
  }
}

variable "vpc_id" {
  description = "ID of the VPC n8n will deploy into. Must contain both public and private subnets with the EKS/ALB subnet tags applied."
  type        = string

  validation {
    condition     = can(regex("^vpc-[a-zA-Z0-9]+$", var.vpc_id))
    error_message = "Value must be a valid VPC ID (e.g. vpc-0123456789abcdef0)."
  }
}

variable "private_subnets" {
  description = "IDs of private subnets (one per AZ, minimum two AZs). RDS, ElastiCache, and EKS nodes attach here."
  type        = list(string)

  validation {
    condition     = length(var.private_subnets) >= 2
    error_message = "At least two private subnets in different AZs are required for RDS Multi-AZ and EKS."
  }
}

variable "public_subnets" {
  description = "IDs of public subnets (one per AZ, minimum two AZs). The ALB attaches here."
  type        = list(string)

  validation {
    condition     = length(var.public_subnets) >= 2
    error_message = "At least two public subnets in different AZs are required for the ALB."
  }
}

variable "vpc_cidr_block" {
  description = "CIDR block of the VPC — used by the RDS and Redis security groups to allow intra-VPC traffic."
  type        = string

  validation {
    condition     = can(cidrhost(var.vpc_cidr_block, 0))
    error_message = "Value must be a valid CIDR block (e.g. 10.0.0.0/16)."
  }
}

variable "certificate_arn" {
  description = "ARN of a pre-validated ACM certificate for n8n_domain. Use this for Cloudflare, GoDaddy, or any DNS provider other than Route53 — the respective examples (examples/cloudflare, examples/godaddy) issue the certificate and pass its ARN here. Set exactly one of certificate_arn or route53_zone_id."
  type        = string
  default     = null

  validation {
    condition     = var.certificate_arn == null ? true : can(regex("^arn:aws:acm:[a-z0-9-]+:[0-9]{12}:certificate/[A-Za-z0-9-]+$", var.certificate_arn))
    error_message = "certificate_arn must be an ACM certificate ARN (arn:aws:acm:<region>:<account>:certificate/<id>). An IAM server certificate ARN, a bare certificate ID, or a certificate ARN from another service is not accepted."
  }

  validation {
    # ACM certificates are regional and an Application Load Balancer can only
    # use one issued in its own region. Reaching for us-east-1 is a common
    # reflex, because that is where CloudFront requires them, and the mistake
    # otherwise survives the whole plan: the ARN is well-formed, nothing in
    # Terraform resolves it, and the Ingress annotation renders. The AWS Load
    # Balancer Controller then fails to attach it and the HTTPS listener never
    # comes up.
    #
    # A hard failure rather than the check block s3_kms_key_arn_region_matches
    # uses for the analogous KMS case, because the outcomes differ in kind: a
    # wrong-region KMS key leaves a working stack that returns AccessDenied on
    # binary data, while a wrong-region certificate means the listener the whole
    # deployment is reached through does not exist.
    #
    # Written as a variable validation rather than a check block for a reason
    # that is easy to trip over: examples/cloudflare and examples/godaddy pass
    # an ARN straight from aws_acm_certificate_validation, which is unknown at
    # plan time. A check block on an unknown condition reports "known after
    # apply" and fails terraform test; Terraform defers a variable validation
    # it cannot evaluate instead, so a literal ARN in tfvars is still checked
    # and a computed one simply passes through.
    #
    # Account is deliberately not compared: a certificate shared into this
    # account from a central one is legitimate.
    condition     = var.certificate_arn == null ? true : split(":", var.certificate_arn)[3] == var.aws_region
    error_message = "certificate_arn is in a different region from aws_region. ACM certificates are regional and an Application Load Balancer can only use one issued in its own region, so the HTTPS listener would fail to come up and the ALB would answer on port 80 only. Reissue or import the certificate in the deployment region. A us-east-1 certificate is only required for CloudFront, not for an ALB."
  }
}

variable "route53_zone_id" {
  description = "Route53 hosted zone ID for the parent of n8n_domain (e.g. the zone for example.com if n8n_domain = n8n.example.com). When set, the module issues a DNS-validated ACM certificate and creates the alias A-record automatically — single terraform apply, no manual DNS steps. Leave null and pass certificate_arn instead. Set exactly one of certificate_arn or route53_zone_id."
  type        = string
  default     = null

  validation {
    condition     = (var.certificate_arn == null) != (var.route53_zone_id == null)
    error_message = "Set exactly one of certificate_arn or route53_zone_id."
  }
}

variable "iam_permissions_boundary_arn" {
  description = "ARN of an IAM policy to attach as the permissions boundary on every IAM role the module creates: EKS cluster, node, S3 Pod Identity, Load Balancer Controller, Cluster Autoscaler, EBS CSI driver and RDS Enhanced Monitoring. Set it when your organization requires a boundary on every role. Null (the default) creates the roles without one."
  type        = string
  default     = null

  validation {
    # Commercial partition only, matching db_kms_key_arn and s3_kms_key_arn and
    # the AWS managed policy ARNs this module attaches elsewhere.
    #
    # The account field accepts the literal `aws` as well as a 12-digit account
    # ID: AWS permits an AWS managed policy to be used as a permissions
    # boundary, and those carry arn:aws:iam::aws:policy/... . Rejecting that
    # shape would fail the plan on a configuration AWS itself accepts.
    condition     = var.iam_permissions_boundary_arn == null ? true : can(regex("^arn:aws:iam::([0-9]{12}|aws):policy/.+$", var.iam_permissions_boundary_arn))
    error_message = "iam_permissions_boundary_arn must be a valid IAM policy ARN (e.g. arn:aws:iam::123456789012:policy/ExamplePermissionsBoundary, or arn:aws:iam::aws:policy/PowerUserAccess for an AWS managed policy)."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes version for the EKS cluster"
  type        = string
  default     = "1.35"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.kubernetes_version))
    error_message = "Value must be a Kubernetes version (e.g. 1.35)."
  }
}

variable "create_eks" {
  description = "When true (the default), the module creates the EKS cluster, node group, node IAM role and Pod Identity Agent addon. Set to false to deploy onto the existing cluster named by existing_eks_cluster_name. The module still creates RDS, Redis, S3, the namespace, and the IAM roles and Pod Identity associations for n8n and the controllers it installs. create_ebs_csi controls the EBS CSI driver separately. See docs/customer-managed-infrastructure.md."
  type        = bool
  default     = true
  nullable    = false
}

variable "existing_eks_cluster_name" {
  description = "Name of the existing EKS cluster to deploy onto. Required when create_eks = false and ignored otherwise. The cluster must be in var.vpc_id and must already run the eks-pod-identity-agent addon, or the plan fails. existing_eks_cluster_prerequisites_confirmed lists what the module cannot check."
  type        = string
  default     = null

  validation {
    condition     = var.create_eks ? true : var.existing_eks_cluster_name != null
    error_message = "existing_eks_cluster_name is required when create_eks = false: the module needs a cluster name to read with data.aws_eks_cluster."
  }
}

# Read only by its own validation block below, which is the whole point: this
# input has no effect on any resource, it exists purely as a plan-time
# attestation gate.
# tflint-ignore: terraform_unused_declarations
variable "existing_eks_cluster_prerequisites_confirmed" {
  description = "Must be true when create_eks = false. Setting it confirms you have checked what the module cannot verify on a cluster it does not own: (1) the cluster has schedulable node capacity for the HPA and KEDA maximums; (2) its node groups carry the Cluster Autoscaler auto-discovery tags (k8s.io/cluster-autoscaler/<cluster>=owned and k8s.io/cluster-autoscaler/enabled=true); (3) its API server is reachable from where terraform apply runs; (4) the IAM role, ServiceAccount and Pod Identity association names the module creates do not collide with existing ones. See docs/customer-managed-infrastructure.md."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = var.create_eks ? true : var.existing_eks_cluster_prerequisites_confirmed
    error_message = "existing_eks_cluster_prerequisites_confirmed must be true when create_eks = false. Read its full description first: it enumerates four specific things this module cannot verify on infrastructure it does not own."
  }
}

variable "create_ebs_csi" {
  description = "When true (the default), the module installs the aws-ebs-csi-driver addon, its IAM role and a default gp3 StorageClass. Set to false when create_eks = false and the existing cluster already runs its own CSI driver: installing a second aws-ebs-csi-driver addon fails. Leave it true on a cluster the module creates."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_webhook_url" {
  description = "Public HTTPS base URL used for webhook callbacks (e.g. <https://webhooks.example.com>). Defaults to https://<n8n_domain> when not set. Override when webhooks are served from a different host than the n8n UI."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_webhook_url == null ? true : can(regex("^https://[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.n8n_webhook_url))
    error_message = "n8n_webhook_url must be an https:// base URL with a host and no whitespace (e.g. \"https://webhooks.example.com\"). n8n hands this value to callers as the address to POST to, so a bare hostname, an http:// URL, or a trailing newline produces webhook URLs that external systems cannot reach, with nothing failing on this side."
  }
}

variable "n8n_license_key" {
  description = "n8n license activation key. The default multi-main topology needs an Enterprise license; a Business license works with n8n_main_hpa_min_replicas = 1. Set exactly one of this, n8n_license_key_secret_ref or n8n_license_cert_secret_ref. Must be null when create_kubernetes_resources = false. See docs/license.md."
  type        = string
  sensitive   = true
  default     = null

  # A hard error rather than the warning an ignored input usually gets: a
  # license key nothing reads would still be written to state.
  validation {
    condition     = var.create_kubernetes_resources ? true : var.n8n_license_key == null
    error_message = "n8n_license_key must be null when create_kubernetes_resources = false. The module creates no Kubernetes Secret in that mode, so the key would be stored in Terraform state and used by nothing. Create the Secret n8n-enterprise-secrets with the key N8N_LICENSE_ACTIVATION_KEY yourself, or name your own Secret with n8n_license_key_secret_ref or n8n_license_cert_secret_ref. See docs/infrastructure-only.md."
  }
}

variable "n8n_license_key_secret_ref" {
  description = "Existing Kubernetes Secret in var.namespace that holds the n8n license key, used instead of n8n_license_key. key defaults to \"license-key\". Set exactly one of n8n_license_key, this, or n8n_license_cert_secret_ref; with create_kubernetes_resources = false, set at most one of the two references. The module does not check the Secret: a wrong name or key shows up as a pod in CreateContainerConfigError. See docs/license.md."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    # In infrastructure-only mode the operator owns the license Secret, so no
    # input is needed: with neither reference set, the Helm values name
    # n8n-enterprise-secrets. The literal n8n_license_key is rejected there by
    # its own validation, so only the two references are counted.
    condition = var.create_kubernetes_resources ? (
      length([
        for v in [var.n8n_license_key, var.n8n_license_key_secret_ref, var.n8n_license_cert_secret_ref] : v if v != null
      ]) == 1
      ) : (
      length([
        for v in [var.n8n_license_key_secret_ref, var.n8n_license_cert_secret_ref] : v if v != null
      ]) <= 1
    )
    error_message = "Set exactly one of n8n_license_key, n8n_license_key_secret_ref, or n8n_license_cert_secret_ref. When create_kubernetes_resources = false, set at most one of n8n_license_key_secret_ref and n8n_license_cert_secret_ref instead."
  }
}

variable "n8n_license_cert_secret_ref" {
  description = "Existing Kubernetes Secret that holds a base64-encoded offline license certificate (N8N_LICENSE_CERT), for clusters that cannot reach n8n's license server. key defaults to \"cert\". Mutually exclusive with n8n_license_key and n8n_license_key_secret_ref. The module does not read or check the Secret. See docs/license.md."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition = (
      var.n8n_license_cert_secret_ref == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_license_cert_secret_ref.name))
      && length(var.n8n_license_cert_secret_ref.name) <= 253
    )
    error_message = "n8n_license_cert_secret_ref.name must be a DNS-1123 subdomain of 253 characters or fewer, which is what Kubernetes requires of a Secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric, with no empty label (e.g. \"n8n-license-cert\")."
  }

  validation {
    condition = (
      var.n8n_license_cert_secret_ref == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", coalesce(var.n8n_license_cert_secret_ref.key, "cert")))
      && length(coalesce(var.n8n_license_cert_secret_ref.key, "cert")) <= 253
    )
    error_message = "n8n_license_cert_secret_ref.key must be a valid Secret key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only."
  }
}

variable "n8n_encryption_key" {
  description = "N8N_ENCRYPTION_KEY value: exactly 64 hexadecimal characters. Leave null (the default) and the module generates one. This is not a rotation mechanism: changing the key on a database that already holds credentials makes every one of them permanently unreadable. Set it only for a first deployment against an empty database, or to restore the original key (from terraform output -raw n8n_encryption_key) into a rebuilt stack. Mutually exclusive with n8n_encryption_key_secret_ref."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.create_kubernetes_resources ? true : var.n8n_encryption_key == null
    error_message = "n8n_encryption_key must be null when create_kubernetes_resources = false. The module creates no Kubernetes Secret in that mode, so the key would be stored in Terraform state and used by nothing. Put the key in the Secret n8n-enterprise-secrets under N8N_ENCRYPTION_KEY yourself, or name your own Secret with n8n_encryption_key_secret_ref. When restoring a database, it must be the key that database's credentials were encrypted under. See docs/infrastructure-only.md."
  }

  validation {
    condition     = var.n8n_encryption_key == null || can(regex("^[0-9a-fA-F]{64}$", var.n8n_encryption_key))
    error_message = "n8n_encryption_key must be exactly 64 hexadecimal characters (32 bytes), the shape random_id.n8n_encryption_key (byte_length = 32) has always produced, or null to let the module generate one."
  }
}

variable "n8n_encryption_key_secret_ref" {
  description = "Existing Kubernetes Secret that holds the n8n encryption key under the key N8N_ENCRYPTION_KEY, used instead of n8n_encryption_key. key must stay at its default, \"N8N_ENCRYPTION_KEY\". Mutually exclusive with n8n_encryption_key. The module does not check the Secret: a missing key shows up as a pod in CreateContainerConfigError. Back the key up yourself, because the n8n_encryption_key output is then null."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.n8n_encryption_key_secret_ref == null || var.n8n_encryption_key == null
    error_message = "Both n8n_encryption_key and n8n_encryption_key_secret_ref are set. Only one may supply the encryption key: remove n8n_encryption_key to consume the referenced Secret, or remove n8n_encryption_key_secret_ref to keep passing the value directly."
  }

  # Written as a nested ternary rather than `== null ||`, per AGENTS.md's
  # consistency rule for guard-style conditions: the null guard gates the
  # `.key` access structurally rather than relying on short-circuit
  # evaluation.
  validation {
    condition     = var.n8n_encryption_key_secret_ref == null ? true : coalesce(var.n8n_encryption_key_secret_ref.key, "N8N_ENCRYPTION_KEY") == "N8N_ENCRYPTION_KEY"
    error_message = "n8n_encryption_key_secret_ref.key must be \"N8N_ENCRYPTION_KEY\" or unset. The chart's n8n.secretEnv helper reads this exact key name from secretRefs.existingSecret and takes no override, unlike the other three secret-reference inputs, whose key the chart does honor."
  }
}

variable "n8n_license_detach_floating_on_shutdown" {
  description = "Whether n8n main pods release their floating license on shutdown (N8N_LICENSE_DETACH_FLOATING_ON_SHUTDOWN). Defaults to false, unlike n8n's own default of true: with more than one main, true makes restarted mains fail the license check and crash-loop. Set to true only on a single-main deployment. See docs/troubleshooting.md."
  type        = bool
  default     = false
}

# ── EKS cluster ───────────────────────────────────────────────────────────────

variable "eks_secrets_encryption_enabled" {
  description = "When true (the default), encrypts Kubernetes Secrets and the EKS control-plane log group with a module-created KMS key (annual rotation, 7-day deletion window). You can turn it on for an existing cluster in place, but you cannot turn it off again: an unencrypted cluster then means a new cluster under a different cluster_name. Set to false before the first apply if you need an unencrypted cluster. See docs/build-time-decisions.md."
  type        = bool
  default     = true
  nullable    = false
}

variable "eks_network_policy_enabled" {
  description = "When true, the module manages vpc-cni as an EKS addon and turns on the VPC CNI's Kubernetes NetworkPolicy enforcement for the whole cluster. It creates no NetworkPolicy objects; write your own. Requires kubernetes_version 1.27 or later. Adopting vpc-cni resets hand-edited aws-node settings (such as WARM_IP_TARGET) to the addon defaults, and setting this back to false does not turn enforcement off. Ignored when create_eks = false. Do not use it in a root module that manages its own vpc-cni addon. See docs/networking.md."
  type        = bool
  default     = false
  nullable    = false

  # Gated on create_eks as well: on the create_eks = false path the module
  # creates no addon, the input is ignored with a check warning, and
  # kubernetes_version is informational only, so there is nothing to guard.
  validation {
    condition = var.create_eks && var.eks_network_policy_enabled ? (
      tonumber(split(".", var.kubernetes_version)[0]) > 1 ||
      (
        tonumber(split(".", var.kubernetes_version)[0]) == 1 &&
        tonumber(split(".", var.kubernetes_version)[1]) >= 27
      )
    ) : true
    error_message = "eks_network_policy_enabled = true requires kubernetes_version 1.27 or later, this module's floor for VPC CNI NetworkPolicy enforcement (AWS documents 1.26.7 on platform version eks.6 or 1.27.4 on eks.5 as the minimum). kubernetes_version is set to ${var.kubernetes_version}. Raise kubernetes_version to 1.27 or later, or leave eks_network_policy_enabled = false."
  }
}

variable "cluster_endpoint_public_access" {
  description = "Whether the EKS API server endpoint is reachable from outside the VPC. Defaults to true so kubectl works immediately after apply. Set to false (with cluster_endpoint_private_access = true) to require VPN/peering/bastion access to the control plane."
  type        = bool
  default     = true
  nullable    = false
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the EKS API server's public endpoint. Defaults to 0.0.0.0/0 (unrestricted) to preserve current behavior. Restrict to your office/VPN CIDRs to clear Checkov findings CKV_AWS_38/CKV_AWS_39 without disabling public access outright. Ignored when cluster_endpoint_public_access = false."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  nullable    = false

  validation {
    condition     = alltrue([for c in var.cluster_endpoint_public_access_cidrs : can(cidrhost(c, 0))])
    error_message = "Every entry must be a valid CIDR block (e.g. 203.0.113.0/24)."
  }

  # An empty list is not "deny all": with the public endpoint enabled and no
  # CIDRs specified, EKS falls back to its own 0.0.0.0/0 default, which is the
  # opposite of what an empty list looks like it does. The input is genuinely
  # ignored when public access is disabled, so a private-only caller may pass an
  # empty list explicitly.
  validation {
    condition     = var.cluster_endpoint_public_access ? length(var.cluster_endpoint_public_access_cidrs) > 0 : true
    error_message = "cluster_endpoint_public_access_cidrs must contain at least one CIDR while cluster_endpoint_public_access = true. To close the public endpoint entirely, set cluster_endpoint_public_access = false (with cluster_endpoint_private_access = true) rather than passing an empty list."
  }
}

variable "cluster_endpoint_private_access" {
  description = "Whether the EKS API server endpoint is also reachable from inside the VPC on private IPs. Defaults to false: in-VPC traffic, including the nodes' kubelets, then reaches the control plane over the public endpoint. Set to true before you restrict or disable public access. At least one of cluster_endpoint_public_access and cluster_endpoint_private_access must be true."
  type        = bool
  default     = false
  nullable    = false

  # EKS requires at least one endpoint access mode. Caught here rather than
  # letting the apply fail against the AWS API several minutes in, or (worse)
  # producing a cluster nothing can reach.
  validation {
    condition     = var.cluster_endpoint_public_access || var.cluster_endpoint_private_access
    error_message = "At least one of cluster_endpoint_public_access or cluster_endpoint_private_access must be true; EKS requires the API server endpoint to be reachable by at least one path."
  }
}

variable "create_namespace" {
  description = "When true (the default), the module creates the namespace named by var.namespace. Set to false to deploy into a namespace that already exists. The module does not check that it exists; the apply fails on the first resource that needs it."
  type        = bool
  default     = true
  nullable    = false
}

variable "create_kubernetes_resources" {
  description = "When true (the default), the module installs the controllers and n8n in the cluster. Set to false for infrastructure-only mode: the module creates AWS resources only, makes no call to the Kubernetes API, and a cluster operator installs n8n from the n8n_helm_values output. It overrides the install_* toggles, create_namespace and create_ingress without a warning, and n8n_license_key and n8n_encryption_key must be null. New deployments only: setting it to false on a running deployment uninstalls n8n and deletes the Secrets and namespace the module created. See docs/infrastructure-only.md."
  type        = bool
  default     = true
  nullable    = false
}

# ── Ingress ───────────────────────────────────────────────────────────────────

variable "create_ingress" {
  description = "When true (the default), the module creates one internet-facing ALB Ingress that routes the webhook paths to the webhook processors and everything else to the mains. Set to false to supply your own Ingress, pointed at the n8n_service_name and n8n_webhook_service_name Services on port 5678. The module then skips the Route 53 alias record but still issues the ACM certificate when route53_zone_id is set. See docs/ingress.md."
  type        = bool
  default     = true
}

variable "ingress_scheme" {
  description = "ALB scheme for the module-managed Ingress: internet-facing (the default) or internal, which keeps n8n reachable only from the VPC and networks connected to it. Changing it on an existing deployment deletes and recreates the ALB, with downtime until DNS points at the new one. Ignored when create_ingress = false. See docs/build-time-decisions.md."
  type        = string
  default     = "internet-facing"

  validation {
    condition     = contains(["internet-facing", "internal"], var.ingress_scheme)
    error_message = "ingress_scheme must be either \"internet-facing\" or \"internal\"."
  }
}

variable "alb_inbound_cidrs" {
  description = "IPv4 CIDR blocks allowed to reach the module-managed ALB (alb.ingress.kubernetes.io/inbound-cidrs). Empty (the default) allows 0.0.0.0/0. The restriction covers the whole load balancer, so it also blocks webhooks from third-party senders outside the ranges; to restrict only the editor, see examples/split-ingress. Has no effect when ingress_annotations sets alb.ingress.kubernetes.io/security-groups. Ignored when create_ingress = false. See docs/ingress.md."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for c in var.alb_inbound_cidrs : can(cidrnetmask(c))])
    error_message = "Each entry in alb_inbound_cidrs must be a valid IPv4 CIDR block including the prefix length (e.g. 203.0.113.0/24, 198.51.100.7/32). IPv6 is not supported: the module leaves the ALB at the controller's default ipv4 address type, where an IPv6 rule can never match. Set the annotation directly through ingress_annotations if you run a dualstack ALB."
  }

  # A CIDR with host bits set (203.0.113.5/24 instead of 203.0.113.0/24) passes
  # cidrnetmask, and LBC's own net.ParseCIDR accepts it too and forwards the raw
  # string, so EC2 is the first thing to reject it, when it builds the security
  # group rule. That surfaces as a stuck reconcile after an apply that looked
  # clean, which is why it is caught here instead.
  validation {
    condition = alltrue([
      for c in var.alb_inbound_cidrs :
      can(cidrnetmask(c)) ? c == "${cidrhost(c, 0)}/${split("/", c)[1]}" : true
    ])
    error_message = "Each entry in alb_inbound_cidrs must be the network address of its block, with no host bits set (203.0.113.0/24, not 203.0.113.5/24). Use /32 for a single address."
  }
}

variable "alb_inbound_prefix_list_ids" {
  description = "VPC managed prefix list IDs allowed to reach the module-managed ALB (alb.ingress.kubernetes.io/security-group-prefix-lists), in addition to alb_inbound_cidrs. It restricts the whole ALB, webhooks included. Each list counts against the rules-per-security-group quota (default 60) by its max-entries weight, twice (ports 80 and 443). A list that does not fit leaves the ALB with no ingress rules while terraform apply reports success. Ignored when create_ingress = false. See docs/troubleshooting.md."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for id in var.alb_inbound_prefix_list_ids : can(regex("^pl-([0-9a-f]{8}|[0-9a-f]{17})$", id))])
    error_message = "Each entry in alb_inbound_prefix_list_ids must be a managed prefix list ID of the form pl-xxxxxxxx (8 or 17 lowercase hex characters, the two lengths AWS issues), not a prefix list name or ARN."
  }
}

variable "ingress_annotations" {
  description = "Extra annotations for the module-managed Ingress, merged over the module's defaults. Use it for Load Balancer Controller settings such as wafv2-acl-arn, subnets, security-groups or group.name. If you override alb.ingress.kubernetes.io/target-group-attributes, include stickiness.enabled=true or WebSocket connections lose session stickiness. Prefer ingress_scheme, alb_ssl_policy, alb_inbound_cidrs and alb_inbound_prefix_list_ids to their annotations. Ignored when create_ingress = false. See docs/ingress.md."
  type        = map(string)
  default     = {}
}

variable "alb_ssl_policy" {
  description = "TLS policy for the ALB HTTPS listener (alb.ingress.kubernetes.io/ssl-policy). Accepts any AWS-published ELB security policy name. Ignored when create_ingress = false or when ingress_annotations sets the same annotation."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"

  validation {
    condition     = can(regex("^ELBSecurityPolicy-", var.alb_ssl_policy))
    error_message = "alb_ssl_policy must be an AWS-published ELB security policy name, beginning with \"ELBSecurityPolicy-\" (e.g. ELBSecurityPolicy-TLS13-1-2-2021-06)."
  }
}

variable "n8n_proxy_hops" {
  description = "Number of trusted reverse proxies in front of n8n (N8N_PROXY_HOPS), which n8n uses to read the client IP from X-Forwarded-For. Count every proxy that adds an X-Forwarded-For entry: an ALB alone is 1 (the default); CloudFront or an Istio gateway plus an ALB is 2. Use a value above 1 only when the inner proxy accepts traffic from the outer one alone, or clients can forge their IP. Set 0 only when nothing proxies traffic to n8n. Cannot be set through n8n_extra_env."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.n8n_proxy_hops >= 0 && var.n8n_proxy_hops == floor(var.n8n_proxy_hops)
    error_message = "n8n_proxy_hops must be a whole number of at least 0."
  }
}

# ── Nodes ─────────────────────────────────────────────────────────────────────
# Multi-main runs 6+ pods (2 main, 2 workers, 2 webhook processors).
# 3 × t3.medium provides enough headroom at startup; HPA scales further.

variable "node_disk_size" {
  description = <<-EOT
    Root EBS volume size in GiB for the EKS worker nodes. Null uses the EKS
    default of 20 GiB.

    About 8 GiB of a node's disk goes to the OS and container images, and
    the kubelet evicts pods at about 2 GiB free. Size for short spikes in
    disk use, not for the steady state.

    Changing this on an existing cluster replaces every node. With
    node_launch_template_enabled = true (the default) EKS does a rolling
    update. With false, Terraform replaces the whole node group. Both need
    spare EC2 quota and subnet IPs.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.node_disk_size == null ? true : var.node_disk_size >= 20
    error_message = "node_disk_size must be at least 20 GiB (the EKS default), or null to use that default."
  }

  validation {
    condition     = var.node_disk_size == null || try(var.node_disk_size == floor(var.node_disk_size), false)
    error_message = "node_disk_size must be a whole number of GiB."
  }
}

variable "node_instance_type" {
  description = "EC2 instance type for the EKS worker nodes. t3.xlarge (4 vCPU, 16 GB) is the recommended minimum for multi-main. Changing it on an existing deployment replaces the node group: the new group comes up before the old one is deleted, so you need EC2 quota and subnet IPs for both, and single-replica pods and running executions can be interrupted. See docs/build-time-decisions.md."
  type        = string
  default     = "t3.xlarge"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*\\.[a-z0-9]+(-[a-z0-9]+)*$", var.node_instance_type))
    error_message = "Value must be a valid EC2 instance type (e.g. t3.xlarge, m5.large)."
  }
}

variable "node_desired" {
  description = "Initial number of worker nodes. Only applies at creation: the node group's desired_size ignores changes afterward so the Cluster Autoscaler can own it without fighting plans/applies."
  type        = number
  default     = 3

  validation {
    condition     = var.node_desired >= 1
    error_message = "Desired node count must be at least 1."
  }

  validation {
    condition     = var.node_desired == floor(var.node_desired) && var.node_desired >= var.node_min && var.node_desired <= var.node_max
    error_message = "node_desired must be a whole number of nodes within [node_min, node_max]. AWS rejects a managed node group whose desiredSize sits outside its own scaling bounds; this only applied at creation, so getting it wrong failed the first apply rather than a later one."
  }
}

variable "node_min" {
  description = "Minimum number of worker nodes"
  type        = number
  default     = 3

  validation {
    condition     = var.node_min >= 1
    error_message = "Minimum node count must be at least 1."
  }

  validation {
    condition     = var.node_min == floor(var.node_min) && var.node_min >= 1
    error_message = "node_min must be a whole number of nodes, 1 or greater."
  }
}

variable "node_max" {
  description = "Maximum number of worker nodes. This is the ceiling the Cluster Autoscaler scales to, so node_max × node_instance_type is the hard cap on schedulable CPU: the autoscaler maxima (n8n_main_hpa_max_replicas, n8n_webhook_hpa_max_replicas, n8n_worker_keda_max_replicas, or n8n_worker_keda_paused_replica_count while paused and larger) and the per-pod CPU requests have to fit inside it. The module warns at plan time when they do not; see README.md → \"Sizing autoscaling against node capacity\"."
  type        = number
  default     = 6
  nullable    = false

  validation {
    condition     = var.node_max >= 1
    error_message = "Maximum node count must be at least 1."
  }

  validation {
    condition     = var.node_max == floor(var.node_max) && var.node_max >= var.node_min
    error_message = "node_max must be a whole number of nodes and must not be below node_min. AWS rejects a managed node group whose scaling config has maxSize below minSize, and nothing before this said so."
  }
}

variable "node_launch_template_enabled" {
  description = <<-EOT
    When true (the default), the node group uses a launch template, so the
    EC2 instances, their root volumes and their primary network interfaces
    carry the module's tags, including aws-apn-id. The template also
    encrypts the root volume with the region's default EBS key. If that
    default is a customer managed KMS key, its key policy must let the Auto
    Scaling service-linked role use it, or new nodes fail to launch.

    Attaching the template to an existing node group replaces the whole
    group. The new group comes up before the old one is deleted, so you need
    EC2 quota and subnet IPs for both. Later changes to the template roll
    out as an EKS managed update, one node at a time.

    Setting this back to false does not reliably detach the template. Plan
    that change with -replace='<module address>.aws_eks_node_group.n8n[0]',
    which replaces the node group again. See
    docs/partner-attribution-tag.md.
  EOT
  type        = bool
  default     = true
  nullable    = false
}

# ── Cluster controllers ────────────────────────────────────────────────────────
# Four Helm-installed controllers run alongside n8n in kube-system (LBC, Cluster
# Autoscaler, metrics-server) and its own keda namespace. All four default to
# installed, matching every module version before these inputs existed.
#
# Each toggle skips only the helm_release. The IAM role, policy and Pod
# Identity association for LBC and Cluster Autoscaler (modules/controllers/iam.tf) are left
# unconditional on purpose: a Pod Identity association does nothing on its own
# until a ServiceAccount matching its namespace and name actually exists, so an
# association with no controller installed is inert, not a live attack surface
# the way, say, an unattached security group rule would be. Leaving IAM in
# place is also what makes the toggle useful for its main purpose: a caller
# whose platform team installs these same charts through GitOps rather than
# Terraform still needs the IAM binding this module creates, just not a second
# Helm release racing the first one for the same ServiceAccount.
#
# Terraform cannot see whether that external install actually exists at plan
# time, so setting any of these to false is a claim only the caller can make.
# Getting it wrong fails at apply, not plan: helm_release.n8n's dependency on
# install_lbc / install_keda (n8n.tf) becomes a no-op, so nothing here blocks
# an apply with no controller behind it. See each variable for what actually
# breaks and how.

variable "install_lbc" {
  description = "When true (the default), the module installs the AWS Load Balancer Controller with Helm. Set to false only when the cluster already runs one. Must stay true when create_ingress = true. The controller's IAM role and Pod Identity association are created when this or create_eks is true; with both false, the module assumes the existing cluster already has an association for the aws-load-balancer-controller ServiceAccount. See docs/customer-managed-infrastructure.md."
  type        = bool
  default     = true

  validation {
    # No module-managed Ingress exists with create_kubernetes_resources =
    # false either, so the combination is accepted there.
    condition     = var.create_kubernetes_resources ? (var.install_lbc || !var.create_ingress) : true
    error_message = "install_lbc = false is incompatible with create_ingress = true: the module-managed Ingress waits for the Load Balancer Controller to provision an ALB, and with no controller installed that wait times out the apply. Either leave install_lbc = true, or set create_ingress = false and point your own Ingress resources at an LBC you install another way. There is no exception for create_eks = false against a cluster whose LBC already works: see docs/customer-managed-infrastructure.md's \"create_eks = false + create_ingress = true\" section for why, and what the two supported options are."
  }
}

variable "lbc_pdb_enabled" {
  description = "When true (the default), the AWS Load Balancer Controller gets a PodDisruptionBudget with maxUnavailable = 1, so a node drain evicts one of its two replicas at a time. Without it, both can stop together and cause brief 502s. Set to false if you manage your own budget for the controller. Ignored when install_lbc = false."
  type        = bool
  default     = true
  nullable    = false
}

variable "install_cluster_autoscaler" {
  description = "When true (the default), the module installs the Cluster Autoscaler with Helm. Set to false only when the cluster already runs one, or when the node group is meant to stay a fixed size. Without an autoscaler nothing adds nodes up to node_max, so lower the HPA and KEDA maximums to what the fixed node count can schedule. Its IAM role and Pod Identity association are created when this or create_eks is true."
  type        = bool
  default     = true
}

variable "install_metrics_server" {
  description = "When true (the default), the module installs metrics-server with Helm. Set to false only when the cluster already serves the metrics.k8s.io API. Without it, CPU-based HPAs read \"cpu: <unknown>\" and stay at their minimum replicas; the apply does not fail."
  type        = bool
  default     = true
}

variable "install_keda" {
  description = "When true (the default), the module installs the KEDA operator with Helm into the keda namespace. Set to false only when the cluster already runs KEDA: the n8n chart always renders a ScaledObject, so the n8n release fails without the KEDA CRDs. Turning this off on a running deployment can hang the apply; delete the n8n ScaledObjects by hand first."
  type        = bool
  default     = true
}

# ── Chart repositories ─────────────────────────────────────────────────────────
# Each helm_release's repository argument, exposed so any of the five charts
# can be pulled from a private mirror instead of its public upstream. Every
# default reproduces the module's own hardcoded value exactly, so leaving all
# five unset is a no-op for every existing deployment. This is the other half
# of air-gapped support: n8n_image_repository already lets the n8n container
# image itself be mirrored, but until these existed the five charts had no
# such input, so a cluster with no egress to their public repositories could
# not come up regardless of what the image pointed at.
#
# A mirror must carry the exact version each chart is pinned to in "Chart
# versions" below, since all five versions are now explicit. Mirroring a
# subset of upstream's versions is the common case, so expect to set the
# matching *_chart_version alongside the repository rather than only the
# repository.

variable "n8n_chart_repository" {
  description = "Helm chart repository for the n8n chart. Defaults to the public upstream (oci://ghcr.io/n8n-io/n8n-helm-chart). Point this at a private mirror, e.g. an ECR OCI repository in this account, for a cluster with no egress to ghcr.io. The mirror must serve the exact chart version named by n8n_chart_version; this module does not verify that a mirrored repository actually carries it."
  type        = string
  default     = "oci://ghcr.io/n8n-io/n8n-helm-chart"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.n8n_chart_repository))
    error_message = "n8n_chart_repository must be a URL starting with https:// or oci://, with a host and no whitespace."
  }
}

variable "lbc_chart_repository" {
  description = "Helm chart repository for the AWS Load Balancer Controller chart. Defaults to the public upstream (https://aws.github.io/eks-charts). Point this at a private mirror for a cluster with no egress to that repository. Ignored when install_lbc = false."
  type        = string
  default     = "https://aws.github.io/eks-charts"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.lbc_chart_repository))
    error_message = "lbc_chart_repository must be a URL starting with https:// or oci://, with a host and no whitespace."
  }
}

variable "cluster_autoscaler_chart_repository" {
  description = "Helm chart repository for the Cluster Autoscaler chart. Defaults to the public upstream (https://kubernetes.github.io/autoscaler). Point this at a private mirror for a cluster with no egress to that repository. Ignored when install_cluster_autoscaler = false."
  type        = string
  default     = "https://kubernetes.github.io/autoscaler"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.cluster_autoscaler_chart_repository))
    error_message = "cluster_autoscaler_chart_repository must be a URL starting with https:// or oci://, with a host and no whitespace."
  }
}

variable "metrics_server_chart_repository" {
  description = "Helm chart repository for the metrics-server chart. Defaults to the public upstream (https://kubernetes-sigs.github.io/metrics-server/). Point this at a private mirror for a cluster with no egress to that repository. Ignored when install_metrics_server = false."
  type        = string
  default     = "https://kubernetes-sigs.github.io/metrics-server/"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.metrics_server_chart_repository))
    error_message = "metrics_server_chart_repository must be a URL starting with https:// or oci://, with a host and no whitespace."
  }
}

variable "keda_chart_repository" {
  description = "Helm chart repository for the KEDA chart. Defaults to the public upstream (https://kedacore.github.io/charts). Point this at a private mirror for a cluster with no egress to that repository. Ignored when install_keda = false."
  type        = string
  default     = "https://kedacore.github.io/charts"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.keda_chart_repository))
    error_message = "keda_chart_repository must be a URL starting with https:// or oci://, with a host and no whitespace."
  }
}

# ── Chart versions ────────────────────────────────────────────────────────────
# The four controller charts alongside n8n's own. n8n_chart_version has always
# been pinned; these four were not passed a `version` at all, which meant the
# installed version was whatever each repository's index happened to serve at
# the moment of the first apply. Two deployments of the same module commit
# could therefore be running different controller versions, and neither the
# plan nor the state made that visible until something broke.
#
# Every default is the version the public repository serves as latest as of
# 2026-08-05, so a fresh apply installs exactly what it would have installed
# unpinned. A deployment that first applied earlier and is still on an older
# chart plans an in-place Helm upgrade to the pinned version on its next apply.
# That is the intended cost: a deliberate, reviewable upgrade in a plan beats a
# version nobody chose. Override any of these to stay where you are.
#
# Bumping a default here is a module change worth its own release note,
# because it upgrades a cluster-scoped controller for every consumer who has
# not pinned. See AGENTS.md → "Adding an input".

variable "n8n_chart_version" {
  description = "n8n Helm chart version to deploy. Must be an exact version, not a constraint: the Helm provider resolves this literally. The module requires chart 2.x: it passes n8n's environment through the chart 2.0 env.shared / env.worker maps, which a 1.x chart silently ignores."
  type        = string
  default     = "2.0.0"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.n8n_chart_version))
    error_message = "n8n_chart_version must be an exact SemVer 2 version such as \"2.0.0\" or \"2.1.0-rc.1\". Helm resolves chart versions literally here, so a range (\">= 1.10\", \"~1.10.0\"), a leading \"v\", or a floating tag is not accepted."
  }

  validation {
    # Guarded by the SemVer-format validation above: an unparsable version
    # already failed that one, so this one stays silent on it rather than
    # crashing on tonumber() below. The major component sits before the
    # first dot regardless of any "-prerelease" or "+build" suffix, so no
    # stripping is needed to read it.
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.n8n_chart_version)) ? tonumber(split(".", var.n8n_chart_version)[0]) >= 2 : true
    error_message = "n8n_chart_version must be chart major 2 or higher. The module passes n8n's environment through chart 2.0's env.shared / env.worker maps (see helm_release.n8n), which a chart 1.x silently ignores in favor of its own pre-2.0 config.extraEnv list, so n8n would start with no database, Redis, encryption key, or any other configuration at all."
  }

  validation {
    # The chart 2.0.0 release candidates do not take the values this module
    # sends for 2.0.0: 2.0.0-rc.1 requires serviceAccount.awsRoleArn with
    # s3.auth.autoDetect and fails the render without it, and both
    # candidates ship an n8n 2.x appVersion whose main process cannot start
    # under 2.0.0's runner settings. Later release candidates are not
    # covered by this rule.
    condition     = !can(regex("^2\\.0\\.0-rc\\.", var.n8n_chart_version))
    error_message = "n8n_chart_version 2.0.0-rc.N is a release candidate that this module no longer supports: the module's values target the stable 2.0.0, which the candidates do not render correctly. Use \"2.0.0\" or later."
  }
}

variable "lbc_chart_version" {
  description = "AWS Load Balancer Controller Helm chart version. Defaults to 3.6.0. The module's documented ALB behaviour (source restrictions, IngressClassParams precedence, the failurePolicy override) was measured on a live cluster at 3.5.0; on 3.6.0 the source restriction and the failurePolicy override were re-verified live and the rest was not re-measured. Helm does not upgrade a chart's CRDs, so an existing cluster keeps its current ones (see CHANGELOG.md). Ignored when install_lbc = false."
  type        = string
  default     = "3.6.0"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.lbc_chart_version))
    error_message = "lbc_chart_version must be an exact SemVer 2 version such as \"3.6.0\". Helm resolves chart versions literally here, so a range (\">= 3.6\", \"~3.6.0\"), a leading \"v\", or a floating tag is not accepted."
  }
}

variable "cluster_autoscaler_chart_version" {
  description = "Cluster Autoscaler Helm chart version. Defaults to 9.59.0. The chart version and the autoscaler's own app version move independently, so read the chart's release notes rather than assuming this tracks a Kubernetes minor. Ignored when install_cluster_autoscaler = false."
  type        = string
  default     = "9.59.0"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.cluster_autoscaler_chart_version))
    error_message = "cluster_autoscaler_chart_version must be an exact SemVer 2 version such as \"9.59.0\". Helm resolves chart versions literally here, so a range (\">= 9.59\", \"~9.59.0\"), a leading \"v\", or a floating tag is not accepted."
  }
}

variable "metrics_server_chart_version" {
  description = "metrics-server Helm chart version. Defaults to 3.14.0, which ships metrics-server 0.9.x and requires Kubernetes 1.34 or newer per the project's compatibility matrix. On a cluster running 1.31 through 1.33 pin \"3.13.1\" (metrics-server 0.8.x, supports 1.31+) or set install_metrics_server = false and manage it yourself. Ignored when install_metrics_server = false."
  type        = string
  default     = "3.14.0"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.metrics_server_chart_version))
    error_message = "metrics_server_chart_version must be an exact SemVer 2 version such as \"3.14.0\". Helm resolves chart versions literally here, so a range (\">= 3.13\", \"~3.13.0\"), a leading \"v\", or a floating tag is not accepted."
  }
}

variable "keda_chart_version" {
  description = "KEDA Helm chart version. The default, 2.21.0, is tested by KEDA on Kubernetes 1.34 to 1.36. On an older cluster, pin a release that KEDA's compatibility matrix covers (\"2.20.2\" on 1.33, \"2.19.0\" on 1.32, \"2.18.3\" on 1.31) as a temporary hold: those releases lack the CVE-2026-77524 fix in 2.21.0. Ignored when install_keda = false."
  type        = string
  default     = "2.21.0"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.keda_chart_version))
    error_message = "keda_chart_version must be an exact SemVer 2 version such as \"2.21.0\". Helm resolves chart versions literally here, so a range (\">= 2.21\", \"~2.21.0\"), a leading \"v\", or a floating tag is not accepted."
  }
}

variable "n8n_image_tag" {
  description = "n8n application image tag (for example \"3.4.1\"). Null (the default) uses the chart's own default; chart 2.0.0 ships n8n 3.4.1. Chart 2.x needs n8n 3.x, so a tag below 3.0 fails the plan. A chart upgrade can change the version of an unpinned application, so pin the running version before you upgrade the chart. See docs/upgrading-n8n.md."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_image_tag))
    error_message = "n8n_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"1.2.3\", \"1.2.3-alpine\"). Set to null to use the selected chart's default."
  }
}

variable "n8n_image_repository" {
  description = "Container image repository for the n8n application, without a tag (for example \"123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n\"). Null (the default) uses the chart's repository. Set the tag through n8n_image_tag. A private registry outside this account's ECR needs n8n_image_pull_secrets. If the tag is not a published n8n version, also set n8n_task_runner_image_tag. See docs/custom-images.md."
  type        = string
  default     = null

  validation {
    # Docker's reference grammar, shared with n8n_task_runner_image_repository.
    # See local.image_repository_regex in locals.tf for how to read it and why
    # each accept and reject is what it is.
    condition     = var.n8n_image_repository == null ? true : can(regex(local.image_repository_regex, var.n8n_image_repository))
    error_message = "n8n_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8n\", \"registry.internal:5000/n8n\", \"n8nio/n8n\", \"[2001:db8::1]:5000/n8n\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default (docker.n8n.io/n8nio/n8n)."
  }

  validation {
    # The chart renders `image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"`,
    # so a tag or digest carried in the repository string would render an
    # unpullable reference like "myrepo/n8n:1.2.3:stable". Catch it at plan time
    # and point at the right input instead of failing at pod start.
    condition     = var.n8n_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_image_repository))[0]))
    error_message = "n8n_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_image_tag instead (e.g. n8n_image_repository = \"myregistry.example.com/n8n\", n8n_image_tag = \"3.4.1\")."
  }

  validation {
    # Docker limits the repository path to 255 characters, measured after it
    # normalizes the reference (distribution/reference v0.6.0, Parse and
    # splitDockerDomain), not the whole string. The registry host is removed
    # when the first component looks like one (localhost, or it contains a
    # dot, a colon or an uppercase letter), and a single-component Docker Hub
    # name gains a "library/" prefix. So "registry.example.com/" plus 255
    # characters is pullable, while a bare 248-character name is not.
    #
    # The host-stripping pattern excludes "_" on purpose. A host label cannot
    # contain one but a path component can, so for "a_b.c/..." Docker first
    # picks "a_b.c" as the host, then Parse fails to match it as one and
    # counts the whole string as the path. "(?s)" keeps a value containing a
    # newline on the grammar validation's message instead of a regex error.
    condition = var.n8n_image_repository == null ? true : length(join("", [
      can(regex("^(?:(?:docker\\.io|index\\.docker\\.io)/)?[^/]+$", var.n8n_image_repository)) ? "library/" : "",
      can(regex("^(?:localhost|[^/_]*[.:A-Z][^/_]*)/", var.n8n_image_repository)) ? regex("(?s)^[^/]+/(.*)$", var.n8n_image_repository)[0] : var.n8n_image_repository,
    ])) <= 255
    error_message = "n8n_image_repository's repository path must be 255 characters or fewer, Docker's limit. The path is measured without the registry host, and a single-component Docker Hub name counts its implicit \"library/\" prefix."
  }
}

variable "n8n_image_pull_secrets" {
  description = "Names of existing kubernetes.io/dockerconfigjson Secrets in var.namespace that the n8n pods use to pull images. Leave empty (the default) for a public registry or an ECR repository in this account. You create and rotate the Secrets. When set, the module creates the n8n ServiceAccount itself and attaches the Secrets to it. For cross-account ECR, add the node_group_role_arn output to the repository policy instead. See docs/custom-images.md."
  type        = list(string)
  default     = []

  validation {
    # A secret name is a DNS-1123 subdomain. Rejecting a malformed one here
    # beats the alternative: the ServiceAccount apply fails partway through,
    # after the cluster and the namespace already exist.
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
    # Kubernetes tolerates a repeated imagePullSecrets entry, but a duplicate
    # here is far more likely to be a copy-paste slip than an intent.
    condition     = length(distinct(var.n8n_image_pull_secrets)) == length(var.n8n_image_pull_secrets)
    error_message = "n8n_image_pull_secrets must not repeat a secret name. Listing one twice adds nothing, since the kubelet tries each entry once."
  }
}

variable "n8n_helm_timeout" {
  description = "Seconds Terraform waits for the n8n Helm release to converge. Increase for large deployments where rolling out 50+ pods (workers + webhook processors + main) exceeds the default. 600s is fine for the default/medium examples; large deployments at 250+ pods need ~1800s."
  type        = number
  default     = 600

  validation {
    condition     = var.n8n_helm_timeout >= 60
    error_message = "n8n_helm_timeout must be at least 60 seconds."
  }
}

variable "n8n_helm_atomic" {
  description = "Whether Helm rolls back a failed n8n install or upgrade. Defaults to false: a failed upgrade fails the apply and leaves the release for you to fix forward or roll back by hand. An automatic rollback restores Kubernetes objects but not the database, so it can start an older n8n against a schema a newer one has migrated. true is safe for a first install onto a new database. Affects only the n8n release. See docs/upgrading-n8n.md and docs/troubleshooting.md."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_timezone" {
  description = "Timezone for n8n (e.g. UTC, America/New_York, Europe/London)"
  type        = string
  default     = "UTC"
}

variable "n8n_log_level" {
  description = "n8n log level. Maps to the N8N_LOG_LEVEL environment variable. One of: silent, error, warn, info, debug, verbose."
  type        = string
  default     = "info"

  validation {
    condition     = contains(["silent", "error", "warn", "info", "debug", "verbose"], var.n8n_log_level)
    error_message = "n8n_log_level must be one of: silent, error, warn, info, debug, verbose."
  }
}

variable "n8n_log_output" {
  description = "n8n log output destination(s). Maps to the N8N_LOG_OUTPUT environment variable. Comma-separated subset of: console, file (e.g. \"console\", \"file\", \"console,file\"). Note: this variable does NOT control log *format* — setting an invalid value (e.g. \"json\") leaves Winston with no transport and silently drops all logs. To emit JSON-formatted logs, configure n8n's logging block separately; this env var only selects destinations."
  type        = string
  default     = "console"

  validation {
    condition     = alltrue([for v in split(",", var.n8n_log_output) : contains(["console", "file"], trimspace(v))])
    error_message = "n8n_log_output only accepts console and/or file (comma-separated, e.g. \"console\" or \"console,file\")."
  }
}

# ── n8n resource requests and limits ──────────────────────────────────────────

variable "n8n_main_cpu_request" {
  description = "CPU request for n8n main pods (e.g. 1000m, 500m)"
  type        = string
  default     = "1000m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_main_cpu_request))
    error_message = "n8n_main_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_main_cpu_limit" {
  description = "CPU limit for n8n main pods (e.g. 2000m, 1000m)"
  type        = string
  default     = "2000m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_main_cpu_limit))
    error_message = "n8n_main_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_main_memory_request" {
  description = "Memory request for n8n main pods (e.g. 2Gi, 1Gi)"
  type        = string
  default     = "2Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_main_memory_request))
    error_message = "n8n_main_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_main_memory_limit" {
  description = "Memory limit for n8n main pods (e.g. 4Gi, 2Gi)"
  type        = string
  default     = "4Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_main_memory_limit))
    error_message = "n8n_main_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_worker_cpu_request" {
  description = "CPU request for n8n worker pods (e.g. 500m, 1000m)"
  type        = string
  default     = "500m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_worker_cpu_request))
    error_message = "n8n_worker_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_worker_cpu_limit" {
  description = "CPU limit for n8n worker pods (e.g. 1000m, 2000m)"
  type        = string
  default     = "1000m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_worker_cpu_limit))
    error_message = "n8n_worker_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_worker_memory_request" {
  description = "Memory request for n8n worker pods (e.g. 1Gi, 2Gi)"
  type        = string
  default     = "1Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_worker_memory_request))
    error_message = "n8n_worker_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_worker_memory_limit" {
  description = "Memory limit for n8n worker pods (e.g. 2Gi, 4Gi)"
  type        = string
  default     = "2Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_worker_memory_limit))
    error_message = "n8n_worker_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_webhook_cpu_request" {
  description = "CPU request for n8n webhook processor pods (e.g. 300m, 500m). This default is sized for typical webhook traffic, not for n8n_reinstall_missing_packages = true: a low request against an npm-install CPU spike is what drives the CPU-based HPA into a scale-up-on-every-rollout loop. Raise to at least 800m when that toggle is on; see n8n_reinstall_missing_packages and docs/troubleshooting.md."
  type        = string
  default     = "300m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_webhook_cpu_request))
    error_message = "n8n_webhook_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_webhook_cpu_limit" {
  description = "CPU limit for n8n webhook processor pods (e.g. 800m, 1000m). Raise to at least 1500m when n8n_reinstall_missing_packages = true; see that variable and docs/troubleshooting.md."
  type        = string
  default     = "800m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_webhook_cpu_limit))
    error_message = "n8n_webhook_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_webhook_memory_request" {
  description = "Memory request for n8n webhook processor pods (e.g. 512Mi, 1Gi). Raise to at least 1Gi when n8n_reinstall_missing_packages = true; see that variable and docs/troubleshooting.md."
  type        = string
  default     = "512Mi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_webhook_memory_request))
    error_message = "n8n_webhook_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_webhook_memory_limit" {
  description = "Memory limit for n8n webhook processor pods (e.g. 1Gi, 2Gi). This default is too low for n8n_reinstall_missing_packages = true: concurrent npm installs plus the n8n baseline can exceed it and OOMKill the pod mid-install into a reinstall/broadcast crash loop. Raise to at least 2Gi when that toggle is on; see that variable and docs/troubleshooting.md."
  type        = string
  default     = "1Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_webhook_memory_limit))
    error_message = "n8n_webhook_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_node_max_old_space_size_mb" {
  description = <<-EOT
    V8 heap limit in MB, set as NODE_OPTIONS=--max-old-space-size=<value> on
    every n8n container. Null (the default) lets V8 size the heap: about
    half the container memory limit, capped near 2 GiB. So a memory limit
    above about 4Gi is not used unless you set this.

    Size it against the smallest of n8n_main_memory_limit,
    n8n_worker_memory_limit and n8n_webhook_memory_limit, and leave about
    25% of that limit for non-heap memory. For example, use about 3072 with
    4Gi limits.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.n8n_node_max_old_space_size_mb == null ? true : var.n8n_node_max_old_space_size_mb >= 256
    error_message = "n8n_node_max_old_space_size_mb must be at least 256 (MB), or null to leave V8's own default in place."
  }

  # Rejected rather than truncated: --max-old-space-size takes an integer, and
  # Node parses a fractional value by discarding everything from the decimal
  # point on. 3072.9 would silently become 3072 and 0.5 would become 0, which
  # is a heap ceiling of zero on every pod. Same treatment the module already
  # gives its other whole-number inputs, e.g. the node-count and replica
  # bounds, which reject a fractional value rather than rounding it.
  validation {
    condition     = var.n8n_node_max_old_space_size_mb == null ? true : floor(var.n8n_node_max_old_space_size_mb) == var.n8n_node_max_old_space_size_mb
    error_message = "n8n_node_max_old_space_size_mb must be a whole number of MB. Node truncates a fractional --max-old-space-size at the decimal point rather than rounding it."
  }
}

# ── Execution settings ────────────────────────────────────────────────────────

variable "n8n_worker_concurrency" {
  description = "Number of jobs each worker pod runs at once (the worker's --concurrency flag). Null (the default) uses n8n's default of 10. Must be null when n8n_execution_concurrency_limit is set to anything other than -1, because n8n then takes worker concurrency from that limit."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_worker_concurrency == null ? true : var.n8n_worker_concurrency >= 1
    error_message = "Worker concurrency must be at least 1, or null to use n8n's own default (10)."
  }
}

variable "n8n_queue_worker_lock_duration" {
  description = "Milliseconds a worker holds a Bull job lock before it must renew it (QUEUE_WORKER_LOCK_DURATION). Null uses n8n's default of 60000. If you set it to 10000 or less, also set n8n_queue_worker_lock_renew_time below it. Cannot be set through n8n_extra_env."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_queue_worker_lock_duration == null ? true : var.n8n_queue_worker_lock_duration >= 1000
    error_message = "n8n_queue_worker_lock_duration must be at least 1000 milliseconds, or null to use n8n's own default. The chart's values.schema.json enforces a minimum of 1000 on redis.worker.lockDuration, so lower values are rejected during Helm schema validation."
  }

  validation {
    condition     = var.n8n_queue_worker_lock_duration == null ? true : var.n8n_queue_worker_lock_duration == floor(var.n8n_queue_worker_lock_duration)
    error_message = "n8n_queue_worker_lock_duration must be a whole number of milliseconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.lockDuration as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }
}

variable "n8n_queue_worker_lock_renew_time" {
  description = "Milliseconds between a worker's renewals of its Bull job lock (QUEUE_WORKER_LOCK_RENEW_TIME). Null uses n8n's default of 10000. Keep it well below n8n_queue_worker_lock_duration, or locks expire before they are renewed and every job looks stalled. A lower value means more Redis commands per running job. Cannot be set through n8n_extra_env."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_queue_worker_lock_renew_time == null ? true : var.n8n_queue_worker_lock_renew_time >= 1000
    error_message = "n8n_queue_worker_lock_renew_time must be at least 1000 milliseconds, or null to use n8n's own default. The chart's values.schema.json enforces a minimum of 1000 on redis.worker.lockRenewTime, so lower values are rejected during Helm schema validation."
  }

  # Compared against effective values rather than literal ones, so this single
  # check also covers a lock duration lowered to 10000ms or below while this
  # variable is left null, where the chart would keep its own 10000ms renewal
  # default. Terraform forbids two variables' validations from referencing each
  # other (it reports a cycle), so the whole invariant is hosted here instead of
  # being split across both variables.
  validation {
    condition     = coalesce(var.n8n_queue_worker_lock_renew_time, 10000) < coalesce(var.n8n_queue_worker_lock_duration, 60000)
    error_message = "The effective Bull lock renewal interval must stay strictly below the effective lock duration, otherwise the lock expires at or before the first renewal ever fires and Bull treats every job as stalled however healthy the worker is. Unset values fall back to the chart's own defaults, 10000ms for n8n_queue_worker_lock_renew_time and 60000ms for n8n_queue_worker_lock_duration, so lowering n8n_queue_worker_lock_duration to 10000ms or less requires setting n8n_queue_worker_lock_renew_time explicitly below it."
  }

  validation {
    condition     = var.n8n_queue_worker_lock_renew_time == null ? true : var.n8n_queue_worker_lock_renew_time == floor(var.n8n_queue_worker_lock_renew_time)
    error_message = "n8n_queue_worker_lock_renew_time must be a whole number of milliseconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.lockRenewTime as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }
}

variable "n8n_queue_worker_stalled_interval" {
  description = <<-EOT
    Milliseconds between Bull's checks for stalled jobs
    (QUEUE_WORKER_STALLED_INTERVAL). Null uses n8n's default of 30000. The
    minimum is 1000: the chart does not accept 0, so stall checking cannot
    be turned off.

    n8n fails a stalled job permanently and does not retry it.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.n8n_queue_worker_stalled_interval == null ? true : var.n8n_queue_worker_stalled_interval >= 1000
    error_message = "n8n_queue_worker_stalled_interval must be at least 1000 milliseconds, or null to use n8n's own default. The chart's values.schema.json enforces a minimum of 1000 on redis.worker.stalledInterval, so lower values (including 0 to disable stall checking) are rejected during Helm schema validation and cannot be set through this module."
  }

  validation {
    condition     = var.n8n_queue_worker_stalled_interval == null ? true : var.n8n_queue_worker_stalled_interval == floor(var.n8n_queue_worker_stalled_interval)
    error_message = "n8n_queue_worker_stalled_interval must be a whole number of milliseconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.stalledInterval as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }
}

variable "n8n_executions_data_save_on_success" {
  description = <<-EOT
    Whether n8n saves execution data for successful executions: "all" or
    "none" (EXECUTIONS_DATA_SAVE_ON_SUCCESS).

    Set it here. n8n_extra_env rejects this name.
  EOT
  type        = string
  default     = "all"
  nullable    = false
  validation {
    condition     = contains(["all", "none"], var.n8n_executions_data_save_on_success)
    error_message = "n8n_executions_data_save_on_success must be \"all\" or \"none\"."
  }
}

variable "n8n_executions_data_save_on_error" {
  description = <<-EOT
    Whether n8n persists execution data for FAILED executions: "all" or "none".
    Verified against n8n source (packages/@n8n/config/src/configs/executions.config.ts:145,
    `saveDataOnError: 'all' | 'none' = 'all'`): there is no "first", and the n8n
    default when the variable is unset is "all".

    Same duplicate-key hazard as `n8n_executions_data_save_on_success`: set it
    here, never through `n8n_extra_env`, which now rejects this exact name
    outright at plan time (see local.n8n_managed_env_names).
  EOT
  type        = string
  default     = "all"
  nullable    = false
  validation {
    condition     = contains(["all", "none"], var.n8n_executions_data_save_on_error)
    error_message = "n8n_executions_data_save_on_error must be \"all\" or \"none\"."
  }
}

variable "n8n_executions_data_save_on_progress" {
  description = <<-EOT
    Whether n8n saves execution data after each node runs, not only at the
    end of the execution (EXECUTIONS_DATA_SAVE_ON_PROGRESS). Enabling it
    adds a database write per node execution. Use it when progress must
    survive a crash mid-run.

    Set it here. n8n_extra_env rejects this name.
  EOT
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_executions_data_save_manual_executions" {
  description = <<-EOT
    Whether n8n saves execution data for manual executions, the runs started
    from the editor (EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS).

    Set it here. n8n_extra_env rejects this name.
  EOT
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_execution_timeout" {
  description = "Default execution timeout in seconds (-1 to disable)"
  type        = number
  default     = 7200
}

variable "n8n_execution_timeout_max" {
  description = "Maximum execution timeout users can configure in seconds"
  type        = number
  default     = 7200
}

variable "n8n_execution_concurrency_limit" {
  description = "Maximum concurrent production executions per worker (N8N_CONCURRENCY_PRODUCTION_LIMIT). The default, -1, disables the limit and leaves concurrency to n8n_worker_concurrency. When you set a positive number, n8n takes worker concurrency from this value and n8n_worker_concurrency must be null."
  type        = number
  default     = -1
  # null means nothing the module can act on: it would read as "set" in the
  # cross-checks below (null != -1) yet render as an unset productionLimit.
  # nullable = false makes an explicit null from a caller fall back to -1.
  nullable = false

  validation {
    # Hosted here rather than on n8n_worker_concurrency because Terraform
    # forbids two variables' validations from referencing each other (a
    # cycle); n8n_queue_worker_lock_renew_time's cross-check against
    # n8n_queue_worker_lock_duration above is the same pattern.
    condition     = var.n8n_worker_concurrency != null ? var.n8n_execution_concurrency_limit == -1 : true
    error_message = "n8n_worker_concurrency and n8n_execution_concurrency_limit both set each worker's concurrency when n8n_worker_concurrency is non-null: n8n uses n8n_execution_concurrency_limit (executions.concurrency.productionLimit) and ignores n8n_worker_concurrency (queueMode.workerConcurrency) whenever this is not -1, and chart 2.0 fails the Helm render outright when both are set in queue mode. Leave n8n_execution_concurrency_limit at -1 while n8n_worker_concurrency is set, or clear n8n_worker_concurrency (leave it null) to control concurrency through n8n_execution_concurrency_limit instead."
  }
}

variable "n8n_pruning_enabled" {
  description = "Whether n8n prunes old execution records. Maps to the chart's executions.pruning.enabled (EXECUTIONS_DATA_PRUNE). When true (the default), n8n deletes executions older than n8n_pruning_max_age or beyond n8n_pruning_max_count. Set to false to keep every execution, for example while an audit or migration needs the full history; the database (and, with n8n_execution_data_storage_mode = \"s3\", the bucket) then grows without bound. EXECUTIONS_DATA_PRUNE cannot be set through n8n_extra_env, because the chart computes it from this value and fails the render on a duplicate."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_pruning_max_age" {
  description = "Maximum age of execution records to retain, in hours (336 = 14 days)"
  type        = number
  default     = 336
}

variable "n8n_pruning_max_count" {
  description = "Maximum number of execution records to retain (0 = no limit)"
  type        = number
  default     = 10000
}

variable "n8n_execution_data_storage_mode" {
  description = "Where n8n stores the data of new executions: \"database\" (the default, PostgreSQL) or \"s3\" (the module's S3 bucket). s3 needs an Enterprise license with feat:executionDataS3. It moves write load off the database but is slower per execution, so use it only when the database is your measured bottleneck. Existing executions are not moved. The bucket has no versioning or backups, and n8n prunes the objects itself, so do not add an S3 lifecycle rule that reaches execution_data/ objects. See docs/execution-data-s3.md."
  type        = string
  default     = "database"
  nullable    = false

  validation {
    condition     = contains(["database", "s3"], var.n8n_execution_data_storage_mode)
    error_message = "n8n_execution_data_storage_mode must be either \"database\" (n8n's default, execution data in PostgreSQL) or \"s3\" (execution data offloaded to the module's S3 bucket). \"filesystem\" is not supported by this module: pod filesystems are ephemeral and unshared in queue mode."
  }
}

# ── Graceful shutdown ─────────────────────────────────────────────────────────

variable "n8n_termination_grace_period" {
  description = "Seconds Kubernetes waits after SIGTERM before force-killing pods. MINIMUM — do not lower below 60. Workers need time to finish in-flight executions before being terminated."
  type        = number
  default     = 60

  validation {
    condition     = var.n8n_termination_grace_period >= 60
    error_message = "Termination grace period must be at least 60 seconds to allow in-flight executions to complete."
  }
}

variable "n8n_prestop_sleep" {
  description = "Seconds the preStop hook sleeps before SIGTERM is sent, giving the load balancer time to drain the pod. MINIMUM — do not lower below 10."
  type        = number
  default     = 10

  validation {
    condition     = var.n8n_prestop_sleep >= 10
    error_message = "Pre-stop sleep must be at least 10 seconds for load balancer drain."
  }
}

variable "n8n_graceful_shutdown_timeout" {
  description = <<-EOT
    Seconds n8n gives running executions to finish after SIGTERM
    (N8N_GRACEFUL_SHUTDOWN_TIMEOUT). Null keeps the chart's default of 30.

    This value plus n8n_prestop_sleep must stay below
    n8n_termination_grace_period, or Kubernetes kills the pod before n8n
    finishes shutting down.

    Set it here. n8n_extra_env, n8n_worker_extra_env and worker pool
    extra_env reject this name.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.n8n_graceful_shutdown_timeout == null ? true : var.n8n_graceful_shutdown_timeout >= 1
    error_message = "n8n_graceful_shutdown_timeout must be at least 1 second, or null to use the chart's own default (30s). The chart's values.schema.json enforces a minimum of 1 on redis.worker.timeout, so zero or negative values are rejected during Helm schema validation."
  }

  validation {
    condition     = var.n8n_graceful_shutdown_timeout == null ? true : var.n8n_graceful_shutdown_timeout == floor(var.n8n_graceful_shutdown_timeout)
    error_message = "n8n_graceful_shutdown_timeout must be a whole number of seconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.timeout as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }

  # Only an explicit value is a hard error. The same rule for the chart's
  # default (null here) is a warning in n8n.tf's
  # graceful_shutdown_fits_grace_period check, because callers who never set
  # this input could already plan with a preStop sleep that leaves less than
  # 30 seconds, and a new plan-time error would break them on upgrade.
  validation {
    condition     = var.n8n_graceful_shutdown_timeout == null ? true : var.n8n_graceful_shutdown_timeout + var.n8n_prestop_sleep < var.n8n_termination_grace_period
    error_message = "n8n_graceful_shutdown_timeout plus n8n_prestop_sleep must stay strictly below n8n_termination_grace_period. Kubernetes starts the terminationGracePeriodSeconds countdown when it invokes preStop, not after preStop finishes, so a sum equal to or above the ceiling leaves n8n's own shutdown no margin before SIGKILL. Lower this value or n8n_prestop_sleep, or raise n8n_termination_grace_period."
  }
}

variable "n8n_webhook_pdb_enabled" {
  description = "When true (the default), the module creates a PodDisruptionBudget with maxUnavailable = 1 for the webhook processors, so a node drain evicts one at a time. It protects nothing with a single replica (n8n_webhook_hpa_min_replicas = 1). Set to false to manage your own budget."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_worker_pdb_enabled" {
  description = "When true (the default), the module creates a PodDisruptionBudget with maxUnavailable = 1 for the default workers, so a node drain evicts one at a time. It protects nothing while only one worker runs; set n8n_worker_keda_min_replicas to 2 or more to make it effective. Does not cover n8n_worker_pools. Set to false to manage your own budget."
  type        = bool
  default     = true
  nullable    = false
}

# ── Task runners ──────────────────────────────────────────────────────────────

variable "n8n_task_runners_enabled" {
  description = "Enable task runner sidecars for isolated JavaScript and Python code execution. In queue mode, upstream chart 2.0.0 places them on workers only, not main or webhook pods."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_task_runner_image_tag" {
  description = "Image tag for the task runner sidecar (n8nio/runners). Null (the default) uses the n8n application image's tag. Set it to the underlying n8n version when your application image has a custom tag (for example n8n_image_tag = \"3.4.1-mypackages\" with n8n_task_runner_image_tag = \"3.4.1\"), or the sidecar image fails to pull and the apply fails. Ignored when n8n_task_runners_enabled = false. See docs/custom-images.md."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_task_runner_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_task_runner_image_tag))
    error_message = "n8n_task_runner_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"3.4.1\"). Set to null to inherit the n8n application image's tag."
  }
}

variable "n8n_task_runner_image_repository" {
  description = "Container image repository for the task runner sidecar, without a tag or digest. Null (the default) uses the chart's repository, n8nio/runners. Set it with n8n_image_repository when you mirror both images to a private registry. Set the tag with n8n_task_runner_image_tag. Pull credentials come from n8n_image_pull_secrets."
  type        = string
  default     = null

  validation {
    # Same grammar as n8n_image_repository; see local.image_repository_regex.
    condition     = var.n8n_task_runner_image_repository == null ? true : can(regex(local.image_repository_regex, var.n8n_task_runner_image_repository))
    error_message = "n8n_task_runner_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8n-runners\", \"registry.internal:5000/runners\", \"n8nio/runners\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default repository."
  }

  validation {
    condition     = var.n8n_task_runner_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_task_runner_image_repository))[0]))
    error_message = "n8n_task_runner_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_task_runner_image_tag instead (e.g. n8n_task_runner_image_repository = \"myregistry.example.com/n8n-runners\", n8n_task_runner_image_tag = \"3.4.1\")."
  }

  validation {
    # Same normalized-path length rule as n8n_image_repository, which explains it.
    condition = var.n8n_task_runner_image_repository == null ? true : length(join("", [
      can(regex("^(?:(?:docker\\.io|index\\.docker\\.io)/)?[^/]+$", var.n8n_task_runner_image_repository)) ? "library/" : "",
      can(regex("^(?:localhost|[^/_]*[.:A-Z][^/_]*)/", var.n8n_task_runner_image_repository)) ? regex("(?s)^[^/]+/(.*)$", var.n8n_task_runner_image_repository)[0] : var.n8n_task_runner_image_repository,
    ])) <= 255
    error_message = "n8n_task_runner_image_repository's repository path must be 255 characters or fewer, Docker's limit. The path is measured without the registry host, and a single-component Docker Hub name counts its implicit \"library/\" prefix."
  }
}

variable "n8n_task_runner_cpu_request" {
  description = "CPU request for task runner sidecar containers (e.g. 200m, 500m)"
  type        = string
  default     = "200m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_task_runner_cpu_request))
    error_message = "n8n_task_runner_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_task_runner_cpu_limit" {
  description = "CPU limit for task runner sidecar containers (e.g. 1, 2000m)"
  type        = string
  default     = "1"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_task_runner_cpu_limit))
    error_message = "n8n_task_runner_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_task_runner_memory_request" {
  description = "Memory request for task runner sidecar containers (e.g. 512Mi, 1Gi)"
  type        = string
  default     = "512Mi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_task_runner_memory_request))
    error_message = "n8n_task_runner_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_task_runner_memory_limit" {
  description = "Memory limit for task runner sidecar containers (e.g. 1Gi, 2Gi)"
  type        = string
  default     = "1Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_task_runner_memory_limit))
    error_message = "n8n_task_runner_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_task_runner_auto_shutdown_timeout" {
  description = "Seconds of inactivity before the runner process shuts down. Set to 0 to disable."
  type        = number
  default     = 15
}

variable "n8n_task_runner_request_timeout" {
  description = "Seconds n8n waits for a task runner to accept a Code node task. Wired to the N8N_RUNNERS_TASK_REQUEST_TIMEOUT env var on the main pod. Increase if Code nodes fail with 'task request timed out' under high concurrency (many parallel Code nodes competing for the single runner sidecar). This governs the wait for a runner to pick the task up; n8n_task_runner_timeout governs how long the task may then run."
  type        = number
  default     = 300
}

# Read only by its own validation block below, the same pattern as
# existing_eks_cluster_prerequisites_confirmed: chart 2.0.0 removed the value it
# used to set, so it is kept only to reject false at plan time until it is
# removed.
# tflint-ignore: terraform_unused_declarations
variable "n8n_task_runner_python_enabled" {
  description = "DEPRECATED: has no effect, and only true is accepted. Chart 2.0.0 removed taskRunners.nativePythonRunner, and n8n 3.0 no longer reads N8N_NATIVE_PYTHON_RUNNER: the task runner image decides whether Python runs, and the default n8nio/runners image runs both JavaScript and Python. Setting this to false fails the plan, because the module can no longer turn Python off. To run without Python, set n8n_task_runner_image_repository and n8n_task_runner_image_tag to a runner image that does not include it. This input will be removed in a future release."
  type        = bool
  default     = true
  nullable    = false

  validation {
    condition     = var.n8n_task_runner_python_enabled
    error_message = "n8n_task_runner_python_enabled = false is no longer supported: chart 2.0.0 removed taskRunners.nativePythonRunner, and the task runner image now decides whether Python runs. Remove the input (it defaults to true and has no effect), and use a runner image without Python through n8n_task_runner_image_repository and n8n_task_runner_image_tag if you need Python off."
  }
}

variable "n8n_task_runner_custom_config" {
  description = <<-EOT
    Mounts a custom task runner launcher config (`n8n-task-runners.json`)
    from a ConfigMap you create, in place of the one in the runner image.
    Null uses the image default. `config_map_key` defaults to
    `n8n-task-runners.json`.

    The launcher config is the only way to set the runner allow-lists, such
    as `N8N_RUNNERS_STDLIB_ALLOW` for the Python runner. The image allows no
    standard library imports by default.

    The ConfigMap replaces the whole file. Copy the file from the running
    image, edit it, and repeat when the runner image changes:

      kubectl exec deploy/n8n-worker -c task-runner -n <namespace> -- \
        cat /etc/n8n-task-runners.json > n8n-task-runners.json
      kubectl create configmap n8n-task-runners-custom -n <namespace> \
        --from-file=n8n-task-runners.json

    With n8n 3.0, a config copied from n8n 2.x must also add
    `--no-experimental-webstorage` to the JavaScript runner's arguments.

    Pods do not pick up a changed ConfigMap. Restart the workers after every
    change:

      kubectl rollout restart deploy/n8n-worker -n <namespace>
      kubectl rollout restart deployment \
        -l app.kubernetes.io/component=worker-group -n <namespace>
  EOT

  type = object({
    config_map_name = string
    config_map_key  = optional(string, "n8n-task-runners.json")
  })
  default = null

  validation {
    # A ConfigMap name is a DNS-1123 subdomain, the same rule the image pull
    # secret names above are held to. The regex also rejects an empty or
    # whitespace-padded name, so no separate non-empty check is needed.
    # Catching a malformed one here beats the alternative: the chart mounts by
    # name and does not create the ConfigMap, so Helm renders a volume
    # Kubernetes rejects, and the task-runner sidecar never starts.
    condition = (
      var.n8n_task_runner_custom_config == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_task_runner_custom_config.config_map_name))
      && length(var.n8n_task_runner_custom_config.config_map_name) <= 253
    )
    error_message = "n8n_task_runner_custom_config.config_map_name must be a DNS-1123 subdomain of 253 characters or fewer, which is what Kubernetes requires of a ConfigMap name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric, with no empty label (e.g. \"n8n-task-runners-custom\"). Surrounding whitespace is not trimmed for you."
  }

  validation {
    # A ConfigMap key is NOT a DNS-1123 subdomain: it is case-sensitive and
    # allows underscores, so the name rule above would reject valid filenames
    # like n8n-task-runners.json only by luck and Foo_Bar.json wrongly. These
    # are Kubernetes' own key rules, including the "." and ".." carve-outs.
    # The contains() and startswith() checks overlap on ".." on purpose: they
    # mirror Kubernetes' own hasChDirPrefix cases one-to-one, so do not
    # "simplify" one away.
    # The chart passes this value straight into subPath, where an empty string
    # mounts the whole ConfigMap directory over the file and the launcher finds
    # no config at all.
    condition = (
      var.n8n_task_runner_custom_config == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", var.n8n_task_runner_custom_config.config_map_key))
      && length(var.n8n_task_runner_custom_config.config_map_key) <= 253
      && !contains([".", ".."], var.n8n_task_runner_custom_config.config_map_key)
      && !startswith(var.n8n_task_runner_custom_config.config_map_key, "..")
    )
    error_message = "n8n_task_runner_custom_config.config_map_key must be a valid ConfigMap key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only, and not \".\", \"..\" or a name starting with \"..\". The chart renders this as the volume mount's subPath, so an empty or malformed key leaves the launcher without its config."
  }

  validation {
    condition     = var.n8n_task_runner_custom_config == null ? true : var.n8n_task_runners_enabled
    error_message = "n8n_task_runner_custom_config requires n8n_task_runners_enabled = true. Without task runners there is no launcher and no sidecar to mount the config into."
  }
}

# ── RDS PostgreSQL ─────────────────────────────────────────────────────────────

variable "db_instance_class" {
  description = "RDS instance class. As a sizing guide, n8n makes about 45 database transactions per execution, so required TPS is roughly target executions per second x 45. Burstable classes (db.t3.*, db.t4g.*) have low connection limits: if you raise the worker, webhook or main replica maximums or add worker pools, raise this or lower db_postgresdb_pool_size. A plan-time check warns when the pools may exceed the class's connections. See docs/sandbox.md."
  type        = string
  default     = "db.t3.small"

  validation {
    condition     = can(regex("^db\\.", var.db_instance_class))
    error_message = "Value must be a valid RDS instance class (e.g. db.t3.small, db.r6g.large)."
  }
}

variable "db_engine_version" {
  description = "PostgreSQL engine version for the RDS instance. Must be a version available from `aws rds describe-db-engine-versions --engine postgres` in the target region — RDS deprecates and removes minor versions over time, and supported versions vary by region. Bump as needed without forking."
  type        = string
  default     = "18.6"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.db_engine_version))
    error_message = "db_engine_version must be of the form MAJOR.MINOR (e.g. 18.4)."
  }
}

variable "db_query_logging_enabled" {
  description = "Attaches a custom RDS parameter group that logs DDL and queries slower than 1 second and sets rds.force_ssl = 1. Enable it on a new deployment, or after confirming the live instance's PostgreSQL major version matches db_engine_version: RDS rejects a parameter group from the wrong major family. The change takes effect on reboot. Ignored when create_database = false."
  type        = bool
  default     = false
  nullable    = false
}

variable "db_multi_az" {
  description = "Deploy RDS in Multi-AZ mode for automatic failover (recommended for production)"
  type        = bool
  default     = true
}

variable "db_apply_immediately" {
  description = <<-EOT
    Applies RDS instance changes during the apply instead of in the next
    maintenance window. Defaults to false.

    With false, a db_instance_class change reports "Apply complete" but AWS
    queues it for the maintenance window, and every later plan shows the
    same change until then. Set this to true for the apply that resizes the
    instance, then unset it. An immediate resize takes several minutes and
    fails over a Multi-AZ instance.

    Ignored when create_database = false.
  EOT
  type        = bool
  default     = false

  # null is not meaningful here: the input also feeds a `!var.db_apply_immediately`
  # term in check.rds_tuning_requires_module_managed_database, and a caller
  # writing `x = null` in a module block must get false rather than aborting
  # the plan on a null operand. See AGENTS.md on nullable.
  nullable = false
}

variable "db_storage_encrypted" {
  description = "When true (the default), encrypts RDS storage, Performance Insights data and the postgresql log group with a KMS key: a module-created key (annual rotation, 7-day deletion window), or your own through db_kms_key_arn. Changing this on an existing instance replaces it; to encrypt an existing database, restore an encrypted copy of a snapshot into a new instance. Ignored when create_database = false. See docs/database.md."
  type        = bool
  default     = true
}

variable "create_db_kms_key" {
  description = "When true (the default), the module creates the KMS key for RDS storage, Performance Insights data and the postgresql log group. Set to false to use a key you own, and supply it in db_kms_key_arn. Ignored when db_storage_encrypted = false or create_database = false. See docs/database.md."
  type        = bool
  default     = true
  nullable    = false

  validation {
    # Gated on create_database && db_storage_encrypted, matching the
    # description's own "ignored when" clause: a BYO-database or
    # storage-unencrypted deployment uses no CMK of any kind, module-managed
    # or otherwise, so create_db_kms_key = false is a genuine no-op there and
    # should not demand an ARN it will never read.
    condition     = (var.create_database && var.db_storage_encrypted) ? (var.create_db_kms_key || var.db_kms_key_arn != null) : true
    error_message = "create_db_kms_key = false requires db_kms_key_arn: with the module not creating a key and no key supplied, there is nothing to encrypt the RDS instance with. Either leave create_db_kms_key = true, or set db_kms_key_arn to a key you own."
  }
}

variable "db_kms_key_arn" {
  description = "ARN of an existing KMS key for RDS storage and Performance Insights encryption. Takes effect only with create_db_kms_key = false. Must be a key ARN, not an alias ARN, for an enabled symmetric encryption key in the module's region; another account is fine. The postgresql log group is not encrypted with this key unless you also set db_logs_kms_key_enabled and db_logs_kms_key_arn. Ignored when db_storage_encrypted = false or create_database = false. See docs/database.md."
  type        = string
  default     = null

  validation {
    # Commercial partition only, like every other ARN this module builds or
    # accepts. Broadening this to arn:aws-us-gov / arn:aws-cn would advertise
    # support the module does not have: the AWS managed policy ARNs in
    # modules/controllers/iam.tf and eks.tf are commercial-partition literals, so an apply in GovCloud
    # fails there regardless of what key was passed in here.
    condition     = var.db_kms_key_arn == null ? true : can(regex("^arn:aws:kms:[a-z0-9-]+:[0-9]{12}:key/[a-zA-Z0-9-]+$", var.db_kms_key_arn))
    error_message = "db_kms_key_arn must be a valid KMS key ARN of the form arn:aws:kms:<region>:<account-id>:key/<key-id>."
  }
}

variable "db_logs_kms_key_enabled" {
  description = "When true, the postgresql CloudWatch log group is encrypted with db_logs_kms_key_arn, which must be set. Use it with create_db_kms_key = false. With false (the default) and your own RDS key, the log group uses CloudWatch's AWS-managed key. See docs/database.md."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = !var.db_logs_kms_key_enabled || var.db_logs_kms_key_arn != null
    error_message = "db_logs_kms_key_enabled = true requires db_logs_kms_key_arn: there is no key to put the postgresql log group on otherwise."
  }

  validation {
    condition     = !var.db_logs_kms_key_enabled || !var.create_db_kms_key
    error_message = "db_logs_kms_key_enabled = true requires create_db_kms_key = false. On the module-managed key path the module's own CMK already carries the AllowCloudWatchLogsEncrypt statement and already encrypts the postgresql log group, so there is nothing this toggle could add."
  }
}

variable "db_logs_kms_key_arn" {
  description = "ARN of an existing KMS key for the postgresql CloudWatch log group, usually the same as db_kms_key_arn. Takes effect only with db_logs_kms_key_enabled = true and create_db_kms_key = false. The key policy must grant logs.<region>.amazonaws.com kms:Encrypt, kms:Decrypt, kms:ReEncrypt*, kms:GenerateDataKey* and kms:DescribeKey; the module cannot check this, and the log group fails to create without it. Same key requirements as db_kms_key_arn. See docs/database.md."
  type        = string
  default     = null

  validation {
    # Same shape and same commercial-partition-only reasoning as
    # db_kms_key_arn above; see the comment there.
    condition     = var.db_logs_kms_key_arn == null ? true : can(regex("^arn:aws:kms:[a-z0-9-]+:[0-9]{12}:key/[a-zA-Z0-9-]+$", var.db_logs_kms_key_arn))
    error_message = "db_logs_kms_key_arn must be a valid KMS key ARN of the form arn:aws:kms:<region>:<account-id>:key/<key-id>."
  }
}

variable "db_snapshot_identifier" {
  description = "Identifier of an RDS snapshot to restore the module-managed database from, or its ARN for a snapshot shared from another account. Use it on a new stack, together with the original n8n_encryption_key, or the restored credentials are unreadable. Setting it on a deployment that already has a database destroys and replaces that database. db_storage_encrypted and db_kms_key_arn must match the snapshot's encryption, and the snapshot's database must be named n8n_enterprise, so use a snapshot of a module-managed instance. Ignored when create_database = false."
  type        = string
  default     = null

  validation {
    condition     = var.db_snapshot_identifier != null ? trimspace(var.db_snapshot_identifier) != "" : true
    error_message = "db_snapshot_identifier must not be blank. Leave it null to create an empty database."
  }
}

variable "db_allocated_storage" {
  description = "Allocated storage for RDS in GB"
  type        = number
  default     = 50

  validation {
    condition     = var.db_allocated_storage >= 20
    error_message = "RDS allocated storage must be at least 20 GB."
  }
}

variable "db_max_allocated_storage" {
  description = "Upper limit in GiB for RDS storage autoscaling. Null (the default) leaves autoscaling off. Must be at least 10% above db_allocated_storage and at most 65536. To turn autoscaling off after storage has grown, set this to null and raise db_allocated_storage to the live allocated size in the same apply. Ignored when create_database = false."
  type        = number
  default     = null

  validation {
    # Integer-exact form of db_max_allocated_storage >= 1.1 * db_allocated_storage:
    # AWS requires the autoscaling ceiling to be at least 10% above the current
    # allocated storage and otherwise rejects it at apply with "Invalid max
    # storage size", not at plan time. AWS enforces this floor against the
    # live allocated_storage, not the configured db_allocated_storage: once
    # autoscaling has already grown storage past the configured value, a
    # ceiling that passes this plan-time check can still be rejected at apply
    # for sitting below 1.1x the live size. Raise db_allocated_storage to
    # match the live size before lowering the ceiling.
    #
    # Written as `null ? true : (...)` rather than `null || (...)`: Terraform
    # only short-circuits `||` from 1.12, and the module allowed 1.11 when
    # this was written, where the right side is still evaluated and arithmetic
    # on the null default aborted the plan for every caller who left this
    # input unset. The floor is now 1.13; the guard stays for consistency.
    condition = var.db_max_allocated_storage == null ? true : (
      var.db_max_allocated_storage * 10 >= var.db_allocated_storage * 11 &&
      var.db_max_allocated_storage <= 65536
    )
    error_message = "db_max_allocated_storage must be null, or at least 10% greater than db_allocated_storage (${var.db_allocated_storage}) and at most 65536 GiB (RDS PostgreSQL's 64 TiB storage ceiling). AWS otherwise rejects the ceiling with 'Invalid max storage size'. Both limits can only hold while db_allocated_storage is at most 59578 GiB; above that, no ceiling is valid, so leave db_max_allocated_storage null."
  }

  # RDS's max_allocated_storage is integer GiB. Without this the fractional
  # value reaches the provider, which does reject it, but blames
  # aws_db_instance.n8n inside the module rather than this input. Failing
  # here names the variable and the line the caller actually wrote, the same
  # reasoning as db_backup_retention_period below. Same `null ? true : (...)`
  # guard as above: floor(null) failed on Terraform 1.11, the floor then.
  validation {
    condition     = var.db_max_allocated_storage == null ? true : var.db_max_allocated_storage == floor(var.db_max_allocated_storage)
    error_message = "db_max_allocated_storage must be a whole number of GiB."
  }
}

variable "db_backup_retention_period" {
  description = "Number of days to retain automated RDS backups. 0 disables automated backups (not recommended, and it also disables point-in-time recovery). AWS allows up to 35 days. Ignored when create_database = false."
  type        = number
  default     = 7
  nullable    = false

  validation {
    condition     = var.db_backup_retention_period >= 0 && var.db_backup_retention_period <= 35
    error_message = "db_backup_retention_period must be between 0 and 35 days."
  }

  # RDS counts retention in whole days. Without this the fractional value
  # reaches the provider, which does reject it, but blames
  # aws_db_instance.n8n inside the module: the caller sees a file they do not
  # own and an attribute name (backup_retention_period) that is not the input
  # they set. terraform validate does not catch it at all. Failing here names
  # the variable and the line the caller actually wrote.
  validation {
    condition     = var.db_backup_retention_period == floor(var.db_backup_retention_period)
    error_message = "db_backup_retention_period must be a whole number of days."
  }
}

variable "db_deletion_protection" {
  description = "Set deletion_protection on the module-managed RDS instance. When true, AWS rejects any Terraform or console request to delete the database. Flip to true for production. Before a deliberate destroy, first set db_deletion_protection = false and apply; to also retain data, set db_skip_final_snapshot = false and provide db_final_snapshot_identifier. Defaults to false so examples and evaluation environments tear down cleanly. Ignored when create_database = false."
  type        = bool
  default     = false
  nullable    = false
}

variable "db_skip_final_snapshot" {
  description = "Skip creating a final DB snapshot before the module-managed RDS instance is deleted. Defaults to true for clean evaluation teardowns. Set to false for production data retention, and provide db_final_snapshot_identifier. Ignored when create_database = false."
  type        = bool
  default     = true
  nullable    = false
}

variable "db_final_snapshot_identifier" {
  description = "Name of the final snapshot taken when db_skip_final_snapshot = false. Required in that case and must be null otherwise. Must be unique in the account and region, or destroy fails. Apply a change to it before you run terraform destroy. Ignored when create_database = false."
  type        = string
  default     = null

  # Format rule, unconditional like db_backup_retention_period's own checks:
  # a blank identifier is wrong in every mode. The two pairing rules below are
  # applicability rules and only bite when the module manages the database.
  validation {
    condition     = var.db_final_snapshot_identifier != null ? trimspace(var.db_final_snapshot_identifier) != "" : true
    error_message = "db_final_snapshot_identifier must not be blank. Leave it null when db_skip_final_snapshot = true."
  }

  # RDS naming rule for snapshot identifiers, enforced at plan time because the
  # alternative is a failed delete after the rest of the stack is already gone.
  # Terraform's RE2 regex has no lookahead, so the "no consecutive hyphens"
  # part is a separate strcontains rather than part of the pattern.
  validation {
    condition = var.db_final_snapshot_identifier != null ? (
      can(regex("^[A-Za-z]([A-Za-z0-9-]*[A-Za-z0-9])?$", var.db_final_snapshot_identifier)) &&
      !strcontains(var.db_final_snapshot_identifier, "--") &&
      length(var.db_final_snapshot_identifier) <= 255
    ) : true
    error_message = "db_final_snapshot_identifier must be 1 to 255 characters, start with a letter, contain only letters, digits and hyphens, and must not end with a hyphen or contain two consecutive hyphens."
  }

  # AWS requires a final snapshot identifier when skip_final_snapshot is false,
  # and the identifier is meaningless when skip_final_snapshot is true. Catch
  # both misconfigurations at plan time rather than at destroy time.
  validation {
    condition     = var.create_database ? (var.db_final_snapshot_identifier != null ? !var.db_skip_final_snapshot : true) : true
    error_message = "db_final_snapshot_identifier is set but db_skip_final_snapshot is true. Set db_skip_final_snapshot = false to keep a final snapshot, or leave db_final_snapshot_identifier null."
  }

  validation {
    condition     = var.create_database ? (!var.db_skip_final_snapshot ? var.db_final_snapshot_identifier != null : true) : true
    error_message = "db_skip_final_snapshot = false requires db_final_snapshot_identifier. Provide a unique snapshot name or set db_skip_final_snapshot = true to skip the final snapshot."
  }
}

variable "db_delete_automated_backups" {
  description = "Delete automated RDS backups when the module-managed RDS instance is destroyed. Defaults to true for clean evaluation teardowns. Set to false to retain automated backups after the instance is gone. Ignored when create_database = false."
  type        = bool
  default     = true
  nullable    = false
}

variable "db_allowed_cidr_blocks" {
  description = "Extra CIDR blocks allowed to reach the module-managed RDS instance on port 5432, in addition to the VPC CIDR. Use it for a corporate network, VPN or peered VPC. Do not add your own rule to the module's security group instead: the next apply removes it. Ignored when create_database = false."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.db_allowed_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Each entry in db_allowed_cidr_blocks must be a valid IPv4 CIDR block (e.g. 10.20.0.0/16)."
  }
}

variable "db_allowed_security_group_ids" {
  description = "Security group IDs allowed to reach the module-managed RDS instance on port 5432, in addition to the VPC CIDR. Prefer it to db_allowed_cidr_blocks for sources inside the VPC, such as a bastion or a migration runner. Ignored when create_database = false."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for id in var.db_allowed_security_group_ids : can(regex("^sg-[0-9a-f]{8,17}$", id))])
    error_message = "Each entry in db_allowed_security_group_ids must be a security group ID of the form sg-xxxxxxxx."
  }
}

variable "create_database" {
  description = "When true (the default), the module creates and manages an Amazon RDS PostgreSQL instance. Set to false to use an external database (e.g. Amazon Aurora created by the caller) — db_host and db_password must then be supplied. Kept as a static boolean rather than `db_host == null` because count expressions cannot depend on values computed at apply time."
  type        = bool
  default     = true
}

variable "db_host" {
  description = "External PostgreSQL host, such as an Aurora cluster endpoint. Required when create_database = false and ignored otherwise. n8n always connects to the database named \"n8n_enterprise\" on it. Do not point two running deployments at the same host: they would share one database."
  type        = string
  default     = null

  validation {
    condition     = var.create_database || var.db_host != null
    error_message = "db_host is required when create_database = false."
  }
}

variable "db_password" {
  description = "Password for the external database specified by db_host. Required when create_database = false, unless db_password_secret_ref supplies it instead; see that variable, which owns the combined validation to avoid a variable-validation dependency cycle between the two. Ignored otherwise: the module generates a random password for its managed RDS instance, or takes db_password_wo when db_password_write_only = true."
  type        = string
  default     = null
  sensitive   = true
}

variable "db_password_secret_ref" {
  description = "Existing Kubernetes Secret in var.namespace that holds the database password. key defaults to \"password\". Use it in place of db_password when create_database = false, and it is required when db_password_write_only = true. Must be null when the module generates the password (create_database = true without db_password_write_only). The module does not read the Secret."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = (var.create_database && !var.db_password_write_only) ? var.db_password_secret_ref == null : true
    error_message = "db_password_secret_ref must stay null when create_database = true and db_password_write_only = false; aws_db_instance.n8n needs the database password's actual value to provision the instance, and a Kubernetes Secret name cannot supply it. Set db_password_write_only = true to supply the password through your own Secret instead, or set create_database = false to use an external database."
  }

  validation {
    condition     = (var.create_database && var.db_password_write_only) ? var.db_password_secret_ref != null : true
    error_message = "db_password_secret_ref is required when db_password_write_only = true: the module cannot write a write-only value into a Kubernetes Secret, so you must supply your own Secret already populated with the same password."
  }

  validation {
    condition     = var.db_password_secret_ref == null || var.db_password == null
    error_message = "Both db_password and db_password_secret_ref are set. Only one may supply the database password: remove db_password to consume the referenced Secret, or remove db_password_secret_ref to keep passing the value directly."
  }

  validation {
    condition     = var.create_database || var.db_password_secret_ref != null || var.db_password != null
    error_message = "db_password or db_password_secret_ref is required when create_database = false."
  }
}

variable "db_password_write_only" {
  description = "When true, the module sets the RDS master password from db_password_wo through a write-only argument, so the password is never stored in Terraform state. Requires db_password_wo and db_password_secret_ref; the module creates no database Secret and the db_password output is null. Must be false when create_database = false. Safe on a new deployment. On an existing instance, follow the migration steps in docs/database.md."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = var.db_password_write_only ? var.create_database : true
    error_message = "db_password_write_only has no effect when create_database = false; the module never manages a password for an external database."
  }
}

variable "db_password_wo" {
  description = "RDS master password as an ephemeral, write-only value. Required when db_password_write_only = true and null otherwise. Pass it from an ephemeral source in your root module (an ephemeral variable or resource), or it is saved in your plan file. Must be 8 to 128 printable ASCII characters, excluding /, \", @ and space. Keep the Secret in db_password_secret_ref in sync with it yourself. See docs/database.md."
  type        = string
  ephemeral   = true
  sensitive   = true
  default     = null

  validation {
    condition     = var.db_password_write_only ? var.db_password_wo != null : true
    error_message = "db_password_wo is required when db_password_write_only = true."
  }

  validation {
    condition     = var.db_password_write_only ? true : var.db_password_wo == null
    error_message = "db_password_wo has no effect when db_password_write_only = false; the module generates and manages its own password in that mode."
  }

  # RDS for PostgreSQL master password constraints: 8 to 128 characters per the
  # CreateDBInstance API reference, printable ASCII without /, " or @ per the
  # same reference, and no space per the RDS User Guide's DB instance settings
  # page. The two AWS sources disagree on the space; rejecting it is the
  # conservative intersection. The message does not echo the value: it is
  # ephemeral and sensitive.
  validation {
    condition = var.db_password_wo == null ? true : (
      length(var.db_password_wo) >= 8 &&
      length(var.db_password_wo) <= 128 &&
      can(regex("^[[:print:]]+$", var.db_password_wo)) &&
      !can(regex("[/\"@ ]", var.db_password_wo))
    )
    error_message = "db_password_wo must be 8 to 128 printable ASCII characters and must not contain a forward slash, a double quote, an at sign, or a space, per the AWS RDS for PostgreSQL master password rules."
  }
}

variable "db_password_wo_version" {
  description = "Version marker for db_password_wo, forwarded to aws_db_instance.n8n's password_wo_version. Increment this value whenever you rotate db_password_wo, Terraform only re-applies a write-only value when its version number changes. Ignored when db_password_write_only = false."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.db_password_wo_version >= 1
    error_message = "db_password_wo_version must be a positive integer (start at 1, increment on each rotation)."
  }

  validation {
    condition     = floor(var.db_password_wo_version) == var.db_password_wo_version
    error_message = "db_password_wo_version must be a positive integer (start at 1, increment on each rotation); fractional values are not allowed."
  }
}

variable "db_ping_timeout_ms" {
  description = <<-EOT
    Milliseconds n8n allows for its database health-check ping before it
    treats the connection as down (`DB_PING_TIMEOUT_MS`). Null uses n8n's
    default of 5000. This input is the only way to set it.

    Raise it when pods return 503s under load while the database is idle.
    The ping uses the same connection pool as requests, so a saturated pool
    makes the ping time out, and the pod then answers every request with a
    503.

    The ping is also limited by db_postgresdb_connection_timeout_ms,
    whichever is lower. A higher value means n8n reacts more slowly to a
    database that is really down.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.db_ping_timeout_ms == null ? true : var.db_ping_timeout_ms > 0
    error_message = "db_ping_timeout_ms must be greater than 0 milliseconds, or null to use n8n's own default of 5000."
  }
}

variable "db_ping_interval_seconds" {
  description = <<-EOT
    Seconds between n8n's database health-check pings
    (`DB_PING_INTERVAL_SECONDS`). Leave null for n8n's own default of 2.
    Unsettable through the chart or `n8n_extra_env`, see db_ping_timeout_ms.

    Each ping consumes a connection from the same pool that serves request
    traffic, so on a saturated pool a shorter interval adds contention to the
    resource already under pressure. Lengthening it reduces that contention at
    the cost of slower detection of a genuinely lost connection.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.db_ping_interval_seconds == null ? true : var.db_ping_interval_seconds > 0
    error_message = "db_ping_interval_seconds must be greater than 0 seconds, or null to use n8n's own default of 2."
  }
}

variable "db_ping_max_failures_before_recovery" {
  description = <<-EOT
    Consecutive failed database pings before n8n destroys and recreates its
    connection pool (`DB_PING_MAX_FAILURES_BEFORE_RECOVERY`). Null uses
    n8n's default of 3. This input is the only way to set it.

    Recreating the pool stalls every running query on the pod. Raise this
    when pings fail because the pool is saturated, not because the database
    is unreachable. See db_ping_timeout_ms.
  EOT
  type        = number
  default     = null

  validation {
    condition = var.db_ping_max_failures_before_recovery == null ? true : (
      var.db_ping_max_failures_before_recovery >= 1 &&
      var.db_ping_max_failures_before_recovery == floor(var.db_ping_max_failures_before_recovery)
    )
    error_message = "db_ping_max_failures_before_recovery must be a whole number of at least 1, or null to use n8n's own default of 3."
  }
}

variable "db_postgresdb_connection_timeout_ms" {
  description = <<-EOT
    Milliseconds n8n waits to open a PostgreSQL connection or to get a free
    slot in its connection pool (`DB_POSTGRESDB_CONNECTION_TIMEOUT`). Null
    uses n8n's default of 20000. Zero disables the timeout. This input is
    the only way to set it.

    It also limits the database health-check ping, together with
    db_ping_timeout_ms: whichever is lower applies.

    Raising it does not fix a saturated pool. Size db_postgresdb_pool_size
    instead.
  EOT
  type        = number
  default     = null

  validation {
    condition = var.db_postgresdb_connection_timeout_ms == null ? true : (
      var.db_postgresdb_connection_timeout_ms >= 0 &&
      var.db_postgresdb_connection_timeout_ms <= 2147483647
    )
    error_message = "db_postgresdb_connection_timeout_ms must be between 0 and 2147483647 milliseconds, or null to use n8n's own default of 20000. Zero disables the pg-pool acquisition timeout. Values above 2147483647 overflow Node.js's timer and are reduced to 1 millisecond."
  }

  validation {
    condition     = var.db_postgresdb_connection_timeout_ms == null ? true : var.db_postgresdb_connection_timeout_ms == floor(var.db_postgresdb_connection_timeout_ms)
    error_message = "db_postgresdb_connection_timeout_ms must be a whole number of milliseconds, or null to use n8n's own default of 20000."
  }
}

variable "db_postgresdb_pool_size" {
  description = "Maximum database connections per n8n process. Multiply it by the maximum main, worker and webhook replica counts, plus every n8n_worker_pools max_replicas, and check the total fits the database's (or PgBouncer's) connection limit. A plan-time check warns when it may not fit db_instance_class. The default of 9 fits the default replica maximums on db.t3.small. See docs/sandbox.md."
  type        = number
  default     = 9

  validation {
    condition     = var.db_postgresdb_pool_size >= 1
    error_message = "db_postgresdb_pool_size must be at least 1."
  }
}

variable "db_postgresdb_ssl_enabled" {
  description = "Whether n8n connects to the database over TLS. With true (the default), the connection is encrypted but the server certificate is not verified unless you also set db_postgresdb_ssl_reject_unauthorized and db_postgresdb_ssl_ca_pem. Set to false when n8n connects to an in-cluster pooler such as PgBouncer that handles TLS to the database. See docs/postgresql-tls.md."
  type        = bool
  default     = true

  # null is not meaningful here: a caller writing x = null in a module block
  # would propagate null into the validation/check conditions below rather
  # than falling back to true, and Terraform rejects a null condition
  # outright ("condition value must be a boolean"). See AGENTS.md on nullable.
  nullable = false
}

variable "db_postgresdb_ssl_reject_unauthorized" {
  description = "Whether n8n verifies the database server's TLS certificate (DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED). Defaults to false: the connection is encrypted but not verified, because the RDS CA is not in Node.js's trust store. Set to true and supply the RDS CA bundle in db_postgresdb_ssl_ca_pem. Ignored when db_postgresdb_ssl_enabled = false. See docs/postgresql-tls.md."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing x = null in a module block
  # would propagate null into the conditional below rather than falling back
  # to false, and Terraform rejects a null condition outright ("condition
  # value must be a boolean"). See AGENTS.md on nullable.
  nullable = false
}

variable "db_postgresdb_ssl_ca_pem" {
  description = "PEM-encoded CA bundle n8n trusts for the database TLS connection. Needed with db_postgresdb_ssl_reject_unauthorized = true against RDS. Use your region's bundle, https://truststore.pki.rds.amazonaws.com/<region>/<region>-bundle.pem, and pass it with file(). At most 131050 bytes, which rules out the combined global-bundle.pem. Changing it rolls the pods. Has no effect when db_postgresdb_ssl_enabled or db_postgresdb_ssl_reject_unauthorized is false. See docs/postgresql-tls.md."
  type        = string
  default     = null

  # Requires PEM certificate framing rather than only rejecting an empty
  # string: a non-empty value that is not actually PEM-encoded (e.g. a DER
  # blob, a truncated download, or plain text) previously passed this
  # validation unnoticed, reached the chart value, and only surfaced as a
  # connection failure once n8n tried to parse it. (?s) makes "." match
  # newlines so a multi-certificate bundle still matches end to end; this does
  # not parse the certificate itself, only its framing.
  validation {
    condition     = var.db_postgresdb_ssl_ca_pem == null ? true : can(regex("(?s)^\\s*-----BEGIN CERTIFICATE-----.*-----END CERTIFICATE-----\\s*$", var.db_postgresdb_ssl_ca_pem))
    error_message = "db_postgresdb_ssl_ca_pem must be null or a PEM-encoded CA bundle (containing -----BEGIN CERTIFICATE----- / -----END CERTIFICATE----- delimiters)."
  }

  # The chart passes database.ssl.ca to every n8n container as the
  # environment variable DB_POSTGRESDB_SSL_CA (chart 1.16.0,
  # templates/_configmap-env.tpl). Linux caps a single environment string,
  # "NAME=value" plus its terminating NUL, at 32 pages (MAX_ARG_STRLEN), which
  # is 131072 bytes with 4 KiB pages. Above that the container fails to start
  # with "argument list too long". 131072 minus "DB_POSTGRESDB_SSL_CA=" (21)
  # minus the NUL leaves 131050, the boundary measured in Docker. Larger pages
  # only raise the kernel limit, so this never accepts a value that fails to
  # start. On a node with larger pages it can reject a value that would work
  # there.
  #
  # The limit is in bytes, and length() counts grapheme clusters: a multibyte
  # character counts once, and so does a CRLF pair, so length() under-counts
  # a bundle saved with Windows line endings (issue #209). base64encode()
  # encodes the string's UTF-8 bytes, so its length (always a multiple of 4)
  # / 4 * 3, minus the "=" padding, is the exact byte count. Same calculation
  # as terraform-azurerm-n8n's postgres_ssl_ca_pem and terraform-google-n8n's
  # db_postgresdb_ssl_ca_pem. It is written out in the condition and again in
  # the message because a local derived from this variable would form a cycle
  # with its own validation.
  #
  # Together with the framing rule above, this is all the module checks. It
  # does not restrict the characters inside the bundle and does not parse the
  # certificates; n8n does that when it connects.
  #
  # Measures the trimmed value, which is what reaches the chart
  # (local.postgres_ssl_ca_values). Not gated on db_postgresdb_ssl_enabled:
  # a bundle this large can never work, so it fails now rather than in the
  # apply that turns SSL on.
  validation {
    condition = var.db_postgresdb_ssl_ca_pem == null ? true : (
      length(base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))) / 4 * 3 -
      length(regex("=*$", base64encode(trimspace(var.db_postgresdb_ssl_ca_pem)))) <= 131050
    )
    error_message = "db_postgresdb_ssl_ca_pem is ${var.db_postgresdb_ssl_ca_pem == null ? 0 : length(base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))) / 4 * 3 - length(regex("=*$", base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))))} bytes in UTF-8 after trimming (CRLF line endings count two bytes each), but may be at most 131050: the chart passes it to each n8n container as an environment variable, and Linux refuses to start a container with a larger one. If the file has CRLF line endings, converting them to LF saves one byte per line. Use the bundle for your region instead of global-bundle.pem: https://truststore.pki.rds.amazonaws.com/<region>/<region>-bundle.pem. If n8n connects to databases in several regions, concatenate only those regional bundles."
  }
}

# ── ElastiCache Redis ──────────────────────────────────────────────────────────

variable "redis_node_type" {
  description = "ElastiCache node type (cache.t3.medium ~$25/month). Sizes the single node when redis_high_availability_enabled = false, and every node in the replication group when it is true, so the Redis line of the bill scales with the node count, not just the type. Ignored when create_elasticache = false."
  type        = string
  default     = "cache.t3.medium"

  validation {
    condition     = can(regex("^cache\\.", var.redis_node_type))
    error_message = "Value must be a valid ElastiCache node type (e.g. cache.t3.medium)."
  }
}

variable "redis_high_availability_enabled" {
  description = "When true, Redis is a two-node ElastiCache replication group (primary and replica in different AZs) with automatic failover, instead of a single node. Queued executions then survive a node loss; n8n pods still restart during a failover unless you raise n8n_redis_timeout_threshold. Redis cost roughly doubles. Enabling it on a default deployment replaces Redis and loses every queued and running execution, so drain first. On a group that already has transit encryption it is an in-place change that takes two applies. See docs/redis.md."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into the count expressions in redis.tf and
  # die with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_snapshot_retention_limit" {
  description = "Number of daily automatic ElastiCache snapshots to retain. 0 disables snapshots. Defaults to 1: this Redis backs n8n's BullMQ queue, not a source of truth, so a snapshot only shortens recovery of in-flight queued executions after a failure. Applies to both Redis topologies, the single-node cluster and the replication group selected by redis_high_availability_enabled, redis_transit_encryption_enabled, or redis_kms_encryption_enabled. Clears Checkov finding CKV_AWS_134."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.redis_snapshot_retention_limit >= 0 && var.redis_snapshot_retention_limit <= 35
    error_message = "redis_snapshot_retention_limit must be between 0 and 35 days."
  }

  validation {
    condition     = var.redis_snapshot_retention_limit == floor(var.redis_snapshot_retention_limit)
    error_message = "redis_snapshot_retention_limit must be a whole number of days."
  }
}

variable "redis_maxmemory_policy" {
  description = "Eviction policy (maxmemory-policy) for the module-managed Redis. The default, \"noeviction\", never removes queue keys: a full Redis rejects writes with an OOM error instead, so size Redis for the queue and n8n's cache together and alert on memory use. Avoid the allkeys-* policies, which can evict job data. A change applies immediately, whatever redis_apply_immediately is set to. See docs/redis.md."
  type        = string
  default     = "noeviction"
  nullable    = false

  validation {
    condition = contains([
      "noeviction", "allkeys-lru", "allkeys-lfu", "allkeys-random",
      "volatile-lru", "volatile-lfu", "volatile-random", "volatile-ttl",
    ], var.redis_maxmemory_policy)
    error_message = "redis_maxmemory_policy must be one of the ElastiCache Redis/Valkey maxmemory policies: noeviction, allkeys-lru, allkeys-lfu, allkeys-random, volatile-lru, volatile-lfu, volatile-random, volatile-ttl."
  }
}

variable "n8n_redis_timeout_threshold" {
  description = "Milliseconds n8n keeps trying to reach Redis before it exits (QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD). Null (the default) uses 10000. With redis_high_availability_enabled = true, set 60000 so pods ride out a failover instead of restarting; 30000 is not enough. The trade-off is that pods take as long to restart when Redis is really down. See docs/redis.md."
  type        = number
  default     = null

  # Below about 2s a single connect timeout (10s, see above) blows the entire
  # budget before ioredis has re-resolved DNS even once, so the process exits on
  # any blip rather than reconnecting. The upper bound is a typo guard: values
  # this large mean a genuinely dead Redis goes unnoticed for many minutes.
  validation {
    condition     = var.n8n_redis_timeout_threshold == null || try(var.n8n_redis_timeout_threshold >= 2000 && var.n8n_redis_timeout_threshold <= 600000, false)
    error_message = "n8n_redis_timeout_threshold must be between 2000 and 600000 milliseconds, or null to leave the chart default (10000) in place."
  }

  validation {
    condition     = var.n8n_redis_timeout_threshold == null || try(var.n8n_redis_timeout_threshold == floor(var.n8n_redis_timeout_threshold), false)
    error_message = "n8n_redis_timeout_threshold must be a whole number of milliseconds."
  }
}

variable "redis_transit_encryption_enabled" {
  description = "Whether n8n and KEDA connect to Redis over TLS. With create_elasticache = true (the default), it also turns on TLS and a generated AUTH token on the module-managed Redis; read the token with terraform output -raw redis_auth_token. Enabling it on a default deployment replaces Redis and loses queued executions, so drain first. On an existing replication group, setting it alone fails at apply: follow the three-step migration in docs/redis-tls.md. With create_elasticache = false, it only declares that redis_host uses TLS; supply any token through redis_auth_token."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into local.redis_tls_active and the other
  # boolean expressions in locals.tf that key off this variable, and die with
  # an opaque "Invalid value for operand". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_kms_encryption_enabled" {
  description = "When true, encrypts Redis at rest with a module-created KMS key (annual rotation, 7-day deletion window). With false (the default), a single-node Redis is unencrypted at rest, and a replication group (high availability or transit encryption on) uses the ElastiCache-managed key. Changing it replaces Redis and loses queued executions, so drain first. Ignored when create_elasticache = false. See docs/build-time-decisions.md."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into the count expressions in redis.tf and
  # die with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_transit_encryption_mode" {
  description = "Which clients the Redis replication group accepts while transit encryption is on. \"required\" (the default) accepts TLS only. \"preferred\" accepts TLS and plaintext, and is only a temporary step for adding TLS to a replication group that already exists. Leave it alone on a new deployment. Ignored when redis_transit_encryption_enabled = false. See docs/redis-tls.md."
  type        = string
  default     = "required"

  # null is not meaningful here: a caller writing `x = null` in a module block
  # should receive the documented "required" default rather than failing the
  # enum validation. See AGENTS.md on nullable.
  nullable = false

  validation {
    condition     = contains(["preferred", "required"], var.redis_transit_encryption_mode)
    error_message = "redis_transit_encryption_mode must be either \"preferred\" or \"required\". AWS spells the third state (no encryption) as transit encryption being off, which is redis_transit_encryption_enabled = false, not a mode."
  }
}

variable "redis_apply_immediately" {
  description = "Applies ElastiCache changes during the apply instead of in the next maintenance window. Defaults to false. Set to true for an apply that changes redis_transit_encryption_mode (AWS rejects it otherwise) or redis_node_type (otherwise the resize waits for the window and every plan repeats it). A resize can take 10 to 40 minutes, and on a single node Redis is unavailable for about two minutes. Unset it afterwards, so other changes wait for the window."
  type        = bool
  default     = false

  # null is not meaningful here, and on ElastiCache it is actively harmful: the
  # attribute is Optional+Computed, so a null reaching the resource keeps
  # whatever value is already in state (see locals.tf). A caller writing
  # `x = null` in a module block must get false, not null. See AGENTS.md on
  # nullable.
  nullable = false
}

variable "create_elasticache" {
  description = "When true (the default), the module creates the ElastiCache Redis that n8n's queue and leader election use. Set to false to use your own Redis and supply redis_host; the module then creates no ElastiCache resources or security group. AUTH and TLS are available through redis_auth_token, redis_auth_token_secret_ref and redis_transit_encryption_enabled. See docs/redis.md."
  type        = bool
  default     = true

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into every Redis-tier count expression and
  # die with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_host" {
  description = "Host of your own Redis. Required when create_elasticache = false and ignored otherwise. It must be reachable from the EKS node subnets on redis_port; you write the security group rules. For a replication group, use its primary endpoint so the name follows a failover. See docs/redis.md."
  type        = string
  default     = null

  # Blank is rejected as well as null. An empty string satisfies "is set" but
  # reaches n8n and KEDA as an empty host, so the apply succeeds and the queue
  # has nowhere to connect: the same succeeds-then-fails-at-runtime shape the
  # check blocks in redis.tf exist to prevent.
  #
  # Written as nested ternaries rather than `||` and `&&` because Terraform 1.9,
  # which CI pins, does not short-circuit either operator. trimspace(null) is a
  # hard error, so the null test has to gate the blank test structurally rather
  # than by evaluation order. See AGENTS.md.
  validation {
    condition = var.create_elasticache ? true : (
      var.redis_host != null ? trimspace(var.redis_host) != "" : false
    )
    error_message = "redis_host is required, and must not be blank, when create_elasticache = false."
  }

  # A padded host such as " redis.internal.example.com " survives the blank test
  # above, because that one only inspects the trimmed value. The module consumes
  # the RAW value: local.redis_host feeds n8n's host field and is interpolated
  # into KEDA's "${local.redis_host}:${local.redis_port}", so the padding is
  # emitted literally and the address never resolves. Rejected rather than
  # trimmed in locals.tf, so that the value the caller sets is the value that
  # gets deployed and a stray space is corrected at its source instead of being
  # silently swallowed. Split from the blank test rather than folded into it so
  # the two mistakes get their own error message.
  #
  # null passes here; the validation above owns that case.
  validation {
    condition = var.create_elasticache ? true : (
      var.redis_host != null ? var.redis_host == trimspace(var.redis_host) : true
    )
    error_message = "redis_host must not have leading or trailing whitespace, because the module wires it into n8n and KEDA verbatim."
  }
}

variable "redis_port" {
  description = "Port of the external Redis specified by redis_host. Ignored when create_elasticache = true, because module-managed ElastiCache always listens on 6379."
  type        = number
  default     = 6379

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise reach `null >= 1` in the validation below and die with an
  # opaque comparison error instead of a clean message. See AGENTS.md.
  nullable = false

  validation {
    condition     = var.redis_port >= 1 && var.redis_port <= 65535
    error_message = "redis_port must be a TCP port between 1 and 65535."
  }

  validation {
    condition     = var.redis_port == floor(var.redis_port)
    error_message = "redis_port must be a whole number."
  }
}

variable "redis_auth_token" {
  description = "AUTH token for your own Redis at redis_host (create_elasticache = false). Leave null if that Redis needs no authentication, or use redis_auth_token_secret_ref instead. Ignored when create_elasticache = true, where the module generates its own token. Stored in a Kubernetes Secret, not in the Helm values."
  type        = string
  sensitive   = true
  default     = null
}

variable "redis_auth_token_secret_ref" {
  description = "Existing Kubernetes Secret in var.namespace that holds the AUTH token for your own Redis, used instead of redis_auth_token. key defaults to \"password\". Only valid with create_elasticache = false, and mutually exclusive with redis_auth_token. The module does not read or check the Secret, so restart the n8n pods yourself after you rotate the token."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.redis_auth_token_secret_ref == null || !var.create_elasticache
    error_message = "redis_auth_token_secret_ref is set while create_elasticache = true. aws_elasticache_replication_group.n8n needs the AUTH token's actual value to provision the module-managed replication group, and a Kubernetes Secret name cannot supply it. Either set create_elasticache = false, or supply the token via redis_auth_token instead."
  }

  validation {
    condition     = var.redis_auth_token_secret_ref == null || var.redis_auth_token == null
    error_message = "Both redis_auth_token and redis_auth_token_secret_ref are set. Only one may supply the Redis AUTH token: remove redis_auth_token to consume the referenced Secret, or remove redis_auth_token_secret_ref to keep passing the value directly."
  }
}

variable "redis_username" {
  description = "ACL username for your own Redis at redis_host (create_elasticache = false). Null (the default) authenticates as Redis's default user. Set it for a named Redis 6+ ACL user, with that user's password in redis_auth_token. The user must be able to run the BullMQ commands on the queue keys, including LLEN on the jobs:wait and jobs:active lists, or worker autoscaling stops. Ignored when create_elasticache = true. Not treated as a secret."
  type        = string
  default     = null

  # Blank is rejected as well as null, for the same reason redis_host rejects it:
  # an empty string satisfies "is set" and then reaches n8n and KEDA as an empty
  # username, which authenticates as nobody. Nested ternaries rather than `&&`,
  # per AGENTS.md's consistency rule for guard-style conditions: the null test
  # gates the blank test structurally (trimspace(null) is a hard error) rather
  # than relying on short-circuit evaluation.
  validation {
    condition     = var.redis_username != null ? trimspace(var.redis_username) != "" : true
    error_message = "redis_username must not be blank. Leave it null to authenticate as Redis's default user."
  }

  # Redis ACL usernames cannot contain whitespace, so any is a copy-paste
  # artifact rather than a name. Rejected rather than trimmed, so the value the
  # caller sets is the value that gets deployed.
  validation {
    condition     = var.redis_username != null ? can(regex("^[^[:space:]]+$", var.redis_username)) : true
    error_message = "redis_username must not contain whitespace: Redis ACL usernames cannot, and the module wires this value into n8n and KEDA verbatim."
  }
}

variable "redis_key_prefix" {
  description = "Prefix for every Redis key this deployment uses. It sets both N8N_REDIS_KEY_PREFIX and QUEUE_BULL_PREFIX, and the KEDA triggers follow it. Null (the default) keeps n8n's defaults (\"n8n\" and \"bull\"). Set a unique value per deployment when two or more n8n deployments share one Redis, or they receive each other's commands. See docs/redis.md."
  type        = string
  default     = null

  validation {
    condition     = var.redis_key_prefix != null ? trimspace(var.redis_key_prefix) != "" : true
    error_message = "redis_key_prefix must not be blank. Leave it null to keep n8n's own default prefixes."
  }

  # n8n and Bull both use ":" as their own internal key-segment delimiter
  # (e.g. "<prefix>:n8n.commands", "<prefix>:jobs:wait"), so a prefix that
  # itself contains ":", whitespace, or other Redis key-pattern metacharacters
  # would produce a technically-valid but confusing key namespace. Restricted
  # to what both n8n's own default ("n8n") and Bull's ("bull") already look
  # like: alphanumerics, hyphens and underscores.
  validation {
    condition     = var.redis_key_prefix != null ? can(regex("^[A-Za-z0-9_-]+$", var.redis_key_prefix)) : true
    error_message = "redis_key_prefix must contain only letters, digits, hyphens and underscores: it becomes a literal Redis key segment (e.g. \"<prefix>:n8n.commands\", \"<prefix>:jobs:wait\"), and \":\" or whitespace in it would produce a confusing or malformed key namespace."
  }
}

# ── S3 ────────────────────────────────────────────────────────────────────────

variable "create_s3_bucket" {
  description = "When true (the default), the module creates and manages an Amazon S3 bucket for n8n binary storage (and execution data, when n8n_execution_data_storage_mode = \"s3\"). Set to false to use an existing bucket you manage yourself: existing_s3_bucket_name must then be supplied. Kept as a static boolean rather than `existing_s3_bucket_name == null` because count expressions cannot depend on values computed at apply time."
  type        = bool
  default     = true
  nullable    = false
}

variable "existing_s3_bucket_name" {
  description = "Name of an existing S3 bucket for n8n to use. Required when create_s3_bucket = false and ignored otherwise. The module grants the n8n pod role access to the bucket but does not manage its public-access block or encryption. If the bucket uses SSE-KMS with your own key, also set s3_kms_key_arn."
  type        = string
  default     = null

  validation {
    condition     = var.create_s3_bucket ? true : var.existing_s3_bucket_name != null
    error_message = "existing_s3_bucket_name is required when create_s3_bucket = false."
  }

  validation {
    condition     = var.existing_s3_bucket_name == null ? true : can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.existing_s3_bucket_name))
    error_message = "existing_s3_bucket_name must be a valid S3 bucket name: 3-63 characters, lowercase letters, numbers, dots, and hyphens only."
  }
}

variable "s3_kms_encryption_enabled" {
  description = "When true (the default), the module-created bucket uses SSE-KMS with a module-created KMS key, or with your own through s3_kms_key_arn. With false, new objects use SSE-S3. The setting applies only to objects written afterwards. Do not change true to false while objects still use the module-created key: Terraform schedules the key for deletion and those objects become unreadable, permanently after 7 days. Ignored when create_s3_bucket = false. See docs/destroy-cleanup.md."
  type        = bool
  default     = true
  nullable    = false
}

variable "create_s3_kms_key" {
  description = "When true (the default), the module creates the KMS key for the S3 bucket it creates. Set to false to use a key you own, and supply it in s3_kms_key_arn. Ignored when s3_kms_encryption_enabled = false or create_s3_bucket = false."
  type        = bool
  default     = true
  nullable    = false

  validation {
    # Gated on create_s3_bucket && s3_kms_encryption_enabled, matching the
    # description's own "ignored when" clause: an SSE-S3 bucket uses no CMK
    # at all, and a caller-supplied bucket has no module-managed bucket for
    # this toggle to govern, so create_s3_kms_key = false is a genuine no-op
    # on either path and should not demand an ARN it will never read here.
    condition     = (var.create_s3_bucket && var.s3_kms_encryption_enabled) ? (var.create_s3_kms_key || var.s3_kms_key_arn != null) : true
    error_message = "create_s3_kms_key = false requires s3_kms_key_arn: with the module not creating a key and no key supplied, the bucket has no CMK to encrypt with. Either leave create_s3_kms_key = true, or set s3_kms_key_arn to a key you own, or set s3_kms_encryption_enabled = false for SSE-S3."
  }
}

variable "s3_kms_key_arn" {
  description = "ARN of an existing KMS key for the S3 bucket. Must be a key ARN, not an alias ARN. With create_s3_kms_key = false, the module-created bucket is encrypted with it. In every case, including your own bucket (create_s3_bucket = false), the module grants the n8n pod role kms:Decrypt, kms:GenerateDataKey and kms:DescribeKey on it. Set it whenever the bucket n8n uses is SSE-KMS encrypted with your key, or S3 reads and writes fail with AccessDenied."
  type        = string
  default     = null

  validation {
    # Same shape and same commercial-partition-only reasoning as db_kms_key_arn.
    condition     = var.s3_kms_key_arn == null ? true : can(regex("^arn:aws:kms:[a-z0-9-]+:[0-9]{12}:key/[a-zA-Z0-9-]+$", var.s3_kms_key_arn))
    error_message = "s3_kms_key_arn must be a valid KMS key ARN of the form arn:aws:kms:<region>:<account-id>:key/<key-id>. Alias ARNs are not accepted: IAM policy Resource elements cannot reference a KMS alias."
  }
}

variable "s3_force_destroy" {
  description = "Allow terraform destroy to delete the module-managed S3 bucket even when it still holds objects. Defaults to true so evaluation environments and example teardowns complete without manual object deletion. Set to false for production retention: an intentional destroy then fails with BucketNotEmpty until you empty the bucket yourself. Ignored when create_s3_bucket = false."
  type        = bool
  default     = true
  nullable    = false
}

# ── HPA: main pods ────────────────────────────────────────────────────────────

variable "n8n_main_hpa_min_replicas" {
  description = "Minimum replicas for the n8n main pods. At 2 or more, multi-main is on and needs an Enterprise license with feat:multipleMainInstances. Set to 1 for a single main, which works with a Business license: the main HPA maximum becomes 1, upgrades use Recreate, and the editor, REST API and scheduled triggers are unavailable whenever the only main is stopped. See docs/license.md and docs/upgrading-n8n.md."
  type        = number
  default     = 2
  nullable    = false

  validation {
    condition     = var.n8n_main_hpa_min_replicas <= var.n8n_main_hpa_max_replicas
    error_message = "n8n_main_hpa_min_replicas must not exceed n8n_main_hpa_max_replicas; Kubernetes rejects an HPA whose minReplicas is above its maxReplicas."
  }

  validation {
    condition     = var.n8n_main_hpa_min_replicas == floor(var.n8n_main_hpa_min_replicas) && var.n8n_main_hpa_min_replicas >= 1
    error_message = "n8n_main_hpa_min_replicas must be a whole number of replicas, 1 or greater. Kubernetes rejects an HPA whose minReplicas is below 1 (scale-to-zero needs the HPAScaleToZero feature gate, which EKS does not enable)."
  }
}

variable "n8n_main_hpa_max_replicas" {
  description = "Maximum replicas for the n8n main pods. Always 1 when n8n_main_hpa_min_replicas = 1. The default of 6 fits the default node group together with the worker and webhook maximums. Raise it together with node_max or node_instance_type, or pods stay Pending with \"Insufficient cpu\". The plan warns when the maximums exceed node capacity."
  type        = number
  default     = 6
  nullable    = false

  validation {
    condition     = var.n8n_main_hpa_max_replicas == floor(var.n8n_main_hpa_max_replicas) && var.n8n_main_hpa_max_replicas >= 1
    error_message = "n8n_main_hpa_max_replicas must be a whole number of replicas, 1 or greater. Kubernetes rejects an HPA whose maxReplicas is below 1, and a fractional value is not a replica count."
  }
}

variable "n8n_main_hpa_cpu_threshold" {
  description = "Target average CPU utilization (%) that triggers scaling of n8n main pods."
  type        = number
  default     = 60

  validation {
    condition     = var.n8n_main_hpa_cpu_threshold == floor(var.n8n_main_hpa_cpu_threshold) && var.n8n_main_hpa_cpu_threshold >= 1 && var.n8n_main_hpa_cpu_threshold <= 100
    error_message = "n8n_main_hpa_cpu_threshold is a target average CPU utilization percentage, so it must be a whole number between 1 and 100. Values above 100 are accepted by Kubernetes but mean the HPA only scales once pods exceed their own CPU request, which is not what this input is for."
  }
}

# ── HPA: webhook processor pods ───────────────────────────────────────────────

variable "n8n_webhook_hpa_enabled" {
  description = "When true (the default), the module creates a CPU-based HPA for the webhook processors. Nothing else scales them. Set to false to use your own autoscaling for the n8n-webhook-processor Deployment; without one it stays at n8n_webhook_hpa_min_replicas."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_webhook_hpa_min_replicas" {
  description = "Minimum replicas for n8n webhook processor pods. HPA will not scale below this. Also becomes the deployment's own replica count: the Helm chart renders spec.replicas unconditionally, so leaving it below the autoscaler floor would make every helm upgrade scale down and then wait for the autoscaler to climb back. Webhook processors take production webhook traffic, so a warm floor is what keeps a traffic ramp from queueing behind pod startup."
  type        = number
  default     = 2
  nullable    = false

  validation {
    condition     = var.n8n_webhook_hpa_min_replicas <= var.n8n_webhook_hpa_max_replicas
    error_message = "n8n_webhook_hpa_min_replicas must not exceed n8n_webhook_hpa_max_replicas; Kubernetes rejects an HPA whose minReplicas is above its maxReplicas."
  }

  validation {
    condition     = var.n8n_webhook_hpa_min_replicas == floor(var.n8n_webhook_hpa_min_replicas) && var.n8n_webhook_hpa_min_replicas >= 1
    error_message = "n8n_webhook_hpa_min_replicas must be a whole number of replicas, 1 or greater. Kubernetes rejects an HPA whose minReplicas is below 1 (scale-to-zero needs the HPAScaleToZero feature gate, which EKS does not enable)."
  }
}

variable "n8n_webhook_hpa_max_replicas" {
  description = "Maximum replicas for the webhook processor pods. The default of 4 fits the default node group and the connection limit of the default db_instance_class together with the main and worker maximums. When you raise it, check node capacity (node_max, node_instance_type) and database connections (db_postgresdb_pool_size, db_instance_class). The plan warns about both."
  type        = number
  default     = 4
  nullable    = false

  validation {
    condition     = var.n8n_webhook_hpa_max_replicas == floor(var.n8n_webhook_hpa_max_replicas) && var.n8n_webhook_hpa_max_replicas >= 1
    error_message = "n8n_webhook_hpa_max_replicas must be a whole number of replicas, 1 or greater. Kubernetes rejects an HPA whose maxReplicas is below 1, and a fractional value is not a replica count."
  }
}

variable "n8n_webhook_hpa_cpu_threshold" {
  description = "Target average CPU utilization (%) that triggers scaling of n8n webhook pods."
  type        = number
  default     = 65

  validation {
    condition     = var.n8n_webhook_hpa_cpu_threshold == floor(var.n8n_webhook_hpa_cpu_threshold) && var.n8n_webhook_hpa_cpu_threshold >= 1 && var.n8n_webhook_hpa_cpu_threshold <= 100
    error_message = "n8n_webhook_hpa_cpu_threshold is a target average CPU utilization percentage, so it must be a whole number between 1 and 100. Values above 100 are accepted by Kubernetes but mean the HPA only scales once pods exceed their own CPU request, which is not what this input is for."
  }
}

variable "n8n_webhook_hpa_scale_up_stabilization_window_seconds" {
  description = "Seconds the webhook processor HPA waits for CPU to stay above its target before scaling up (0 to 3600). The default, 0, scales up immediately. Raise it (for example to 300) if a short CPU spike at pod start, such as from n8n_reinstall_missing_packages, causes unneeded scale-ups."
  type        = number
  default     = 0

  validation {
    condition     = var.n8n_webhook_hpa_scale_up_stabilization_window_seconds >= 0 && var.n8n_webhook_hpa_scale_up_stabilization_window_seconds <= 3600
    error_message = "n8n_webhook_hpa_scale_up_stabilization_window_seconds must be between 0 and 3600 seconds, the range the Kubernetes HPA API enforces."
  }
}

# ── Observability ─────────────────────────────────────────────────────────────

variable "n8n_metrics_enabled" {
  description = "Enables n8n's Prometheus metrics endpoint (N8N_METRICS=true) on every n8n pod, at /metrics on port 5678. The module adds no scrape configuration; point your own Prometheus at it. For Bull queue depth, use redis_exporter_enabled. See docs/observability.md."
  type        = bool
  default     = false
}

variable "redis_exporter_enabled" {
  description = "Deploys a redis_exporter pod and a Service on port 9121, pointed at the module's Redis with the same credentials n8n uses. Turn it on when you scrape Prometheus metrics and want Bull queue depth, which n8n's own /metrics does not report reliably with more than one main. Scrape it through the prometheus.io pod annotations or a ServiceMonitor. Independent of n8n_metrics_enabled. See docs/observability.md."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into the exporter count expressions and die
  # with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_exporter_image" {
  description = "Image for the redis_exporter, used when redis_exporter_enabled = true. Defaults to the upstream image pinned by tag and digest. Override it to pull from a private mirror. The image must include a CA bundle in /etc/ssl/certs and must work as UID 59000, which the module sets. With an external Redis reached through a CNAME, the exporter's TLS verification fails, because the module does not set the TLS server name."
  type        = string
  default     = "oliver006/redis_exporter:v1.90.0@sha256:a129504e65b87c54f79bc92f1afc403475e8ff646a3d7512de469904ceddf986"
  nullable    = false

  # Whitespace is rejected, not trimmed. A padded or internally-spaced
  # reference survives a blank check but reaches Kubernetes as an unpullable
  # image, so the pod sits in ImagePullBackOff with an error naming the
  # registry rather than this input. Same succeeds-then-fails-at-runtime shape
  # the redis_host validations exist to prevent, and rejected at its source so
  # the value the caller sets is the value that gets deployed.
  validation {
    condition     = can(regex("^[^[:space:]]+$", var.redis_exporter_image))
    error_message = "redis_exporter_image must be non-blank and contain no whitespace. Leave the default in place, or set a reachable image reference."
  }
}

variable "n8n_templates_enabled" {
  description = "Enable n8n's workflow templates and template suggestions. Maps to N8N_TEMPLATES_ENABLED. When false, sets N8N_TEMPLATES_ENABLED=false on all n8n pods (main, worker, webhook processor) via env.shared. Defaults to true, matching n8n's own default — note that explicitly setting true emits no env var (n8n's default already applies). Set to false to hide the templates library, e.g. when enforcing curated internal workflows."
  type        = bool
  default     = true
}

variable "n8n_personalization_enabled" {
  description = "Whether n8n asks users personalization survey questions and tailors content/recommendations based on the answers. Maps to N8N_PERSONALIZATION_ENABLED. When false, sets N8N_PERSONALIZATION_ENABLED=false on all n8n pods (main, worker, webhook processor) via env.shared. Defaults to true, matching n8n's own default — note that explicitly setting true emits no env var (n8n's default already applies). Set to false to skip the personalization survey, e.g. on shared or ephemeral instances."
  type        = bool
  default     = true
}

# ── Community packages ────────────────────────────────────────────────────────

variable "n8n_reinstall_missing_packages" {
  description = "Reinstalls community packages recorded in the database but missing from a pod's filesystem at startup (N8N_REINSTALL_MISSING_PACKAGES). Needed for community nodes installed through the UI to work on every pod. Every pod then runs npm installs at boot, so raise the webhook processor CPU and memory above the defaults, or expect HPA thrash and OOM kills during rolling restarts. A custom image avoids this. See docs/custom-images.md and docs/troubleshooting.md."
  type        = bool
  default     = false
}

variable "n8n_community_packages_registry" {
  description = "npm registry that community packages are installed from (N8N_COMMUNITY_PACKAGES_REGISTRY). Null (the default) uses https://registry.npmjs.org. Any other value needs a license with the custom registry feature, or installs fail. For a registry that needs authentication, pass N8N_COMMUNITY_PACKAGES_AUTH_TOKEN through n8n_extra_env, which stores it in plain text in Terraform state."
  type        = string
  default     = null

  validation {
    # A scheme check alone accepted a bare "https://", which n8n only rejects
    # when it first tries to install a package. Require a host, and a numeric
    # port if one is given, so a truncated value fails at plan instead.
    condition     = var.n8n_community_packages_registry == null ? true : can(regex("^https?://[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.n8n_community_packages_registry))
    error_message = "n8n_community_packages_registry must be a registry URL with a host, starting with http:// or https://, with an optional numeric port and path, and no whitespace (e.g. https://npm.internal.example.com, https://npm.internal.example.com:4873/repository/npm-group). Set to null to use n8n's default (https://registry.npmjs.org)."
  }
}

variable "n8n_custom_extensions_path" {
  description = "Absolute path in the n8n container that n8n scans for custom nodes at startup (N8N_CUSTOM_EXTENSIONS), for example \"/opt/n8n-nodes\". Put the nodes there with a custom image (n8n_image_repository) or a volume (n8n_extra_volumes and n8n_extra_volume_mounts). The path must be outside /home/node/.n8n. Nodes loaded this way are registered under the package name CUSTOM, so workflows that reference the npm package's node type do not resolve. See docs/custom-images.md."
  type        = string
  default     = null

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
    # The chart mounts the `data` volume at /home/node/.n8n on the main
    # deployment only (templates/deployment-main.yaml), and the module leaves
    # persistence.enabled at the chart default, so that volume is an emptyDir.
    # Anything the image placed under that path is therefore hidden on mains
    # while still present on workers and webhook processors: the nodes load on
    # some pod types and not others, which surfaces as workflows that run on a
    # worker but fail to open in the editor.
    condition = var.n8n_custom_extensions_path == null ? true : !(
      var.n8n_custom_extensions_path == "/home/node/.n8n" ||
      startswith(var.n8n_custom_extensions_path, "/home/node/.n8n/")
    )
    error_message = "n8n_custom_extensions_path must not be inside /home/node/.n8n. The chart mounts an emptyDir there on main pods, which hides whatever the image baked in, so the nodes would load on workers and webhook processors but not on mains. Use a path outside it, for example /opt/n8n-nodes."
  }
}

variable "n8n_extra_volumes" {
  description = "Volumes to add to the main, worker and webhook processor pods. Each entry needs a unique name and exactly one source: config_map, secret or persistent_volume_claim. default_mode is an octal string such as \"0644\". The names \"data\" and \"task-runner-config\" are reserved. Mount them with n8n_extra_volume_mounts. See docs/custom-images.md."
  type = list(object({
    name = string
    config_map = optional(object({
      name         = string
      default_mode = optional(string)
    }))
    secret = optional(object({
      secret_name  = string
      default_mode = optional(string)
    }))
    persistent_volume_claim = optional(object({
      claim_name = string
      read_only  = optional(bool)
    }))
  }))
  default = []

  validation {
    condition = alltrue([
      for volume in var.n8n_extra_volumes :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", volume.name)) && length(volume.name) <= 63
    ])
    error_message = "Every n8n_extra_volumes name must be a DNS-1123 label, which is what Kubernetes requires of a volume name: 63 characters or fewer of lowercase alphanumerics and hyphens, starting and ending with an alphanumeric (e.g. \"custom-nodes\")."
  }

  validation {
    condition     = length(distinct([for volume in var.n8n_extra_volumes : volume.name])) == length(var.n8n_extra_volumes)
    error_message = "n8n_extra_volumes names must be unique. Kubernetes rejects a pod spec with two volumes of the same name, so the whole release fails to render rather than one entry losing out."
  }

  validation {
    # `data` is the chart's own volume, mounted at /home/node/.n8n on main pods.
    # `task-runner-config` appears when taskRunners.customConfig is enabled,
    # i.e. whenever n8n_task_runner_custom_config is set.
    # Reusing either name collides inside the rendered pod spec.
    condition = alltrue([
      for volume in var.n8n_extra_volumes :
      !contains(["data", "task-runner-config"], volume.name)
    ])
    error_message = "n8n_extra_volumes must not use the names \"data\" or \"task-runner-config\". The chart declares both itself (data is the n8n home volume on main pods), and a duplicate volume name makes Kubernetes reject the whole pod spec. Pick another name."
  }

  validation {
    condition = alltrue([
      for volume in var.n8n_extra_volumes :
      length([
        for source in [volume.config_map, volume.secret, volume.persistent_volume_claim] :
        source if source != null
      ]) == 1
    ])
    error_message = "Every n8n_extra_volumes entry must set exactly one of config_map, secret or persistent_volume_claim. A volume with no source, or with two, is not a thing Kubernetes can mount."
  }

  validation {
    # The `if` filters run before the mode is read, so an entry whose source is
    # a persistent_volume_claim never has default_mode looked up on a null.
    condition = alltrue([
      for mode in concat(
        [for volume in var.n8n_extra_volumes : volume.config_map.default_mode if volume.config_map != null],
        [for volume in var.n8n_extra_volumes : volume.secret.default_mode if volume.secret != null],
      ) : mode == null ? true : can(regex("^0?[0-7]{3}$", mode))
    ])
    error_message = "Every default_mode in n8n_extra_volumes must be a three-digit octal string, optionally with a leading zero (e.g. \"0644\" or \"755\"). It is a string on purpose: Terraform reads the number 0644 as decimal 644, which is octal 1204, so the files would land with permissions nobody asked for."
  }
}

variable "n8n_extra_volume_mounts" {
  description = "Where the n8n container mounts the volumes in n8n_extra_volumes, on the main, worker and webhook processor pods. The task runner sidecar does not get them. Every name must match a volume in n8n_extra_volumes. read_only defaults to true. See docs/custom-images.md."
  type = list(object({
    name       = string
    mount_path = string
    sub_path   = optional(string)
    read_only  = optional(bool, true)
  }))
  default = []

  validation {
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      contains([for volume in var.n8n_extra_volumes : volume.name], mount.name)
    ])
    error_message = "Every n8n_extra_volume_mounts name must match a volume declared in n8n_extra_volumes. A mount referring to a volume that does not exist leaves the pods stuck in CreateContainerConfigError, which is a slow way to learn about a typo."
  }

  validation {
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      can(regex("^/[^[:space:]]*$", mount.mount_path)) && !can(regex("//|/\\.\\.?(/|$)", mount.mount_path))
    ])
    error_message = "Every n8n_extra_volume_mounts mount_path must be a canonical absolute path with no whitespace: no repeated slashes and no \".\" or \"..\" components (e.g. \"/opt/n8n-nodes\"). The canonical form is what makes the collision checks below comparisons rather than guesses."
  }

  validation {
    # Every other rule here is a string comparison, so one directory has to have
    # one spelling. "/home/node/.n8n/" is the same mount target as
    # "/home/node/.n8n" and would slip past the check below it, and a trailing
    # slash also breaks the prefix test that decides whether a mount covers
    # n8n_custom_extensions_path, turning a working config into a warning.
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      !endswith(mount.mount_path, "/")
    ])
    error_message = "No n8n_extra_volume_mounts mount_path may end in a slash: write \"/opt/n8n-nodes\", not \"/opt/n8n-nodes/\". The two name the same directory, so allowing both would let a mount collide with one the chart already declares while comparing as different, and would break the test for whether a mount covers n8n_custom_extensions_path. Mounting at \"/\" is rejected by the same rule, which is intended."
  }

  validation {
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      mount.mount_path != "/home/node/.n8n"
    ])
    error_message = "n8n_extra_volume_mounts must not mount at /home/node/.n8n exactly. The chart already mounts its own `data` volume there on main pods, and Kubernetes rejects a container with two mounts on the same path, so the release would fail to apply. A path underneath it is fine, as is any path outside it."
  }

  validation {
    condition     = length(distinct([for mount in var.n8n_extra_volume_mounts : mount.mount_path])) == length(var.n8n_extra_volume_mounts)
    error_message = "n8n_extra_volume_mounts mount_path values must be unique. Two mounts on one path is a pod spec Kubernetes rejects outright."
  }
}

variable "n8n_community_packages_prevent_loading" {
  description = "Prevent installed community packages from being loaded at runtime. Maps to N8N_COMMUNITY_PACKAGES_PREVENT_LOADING. When true, n8n leaves the community-packages management surface in place but skips loading the package code, which is useful for locking an instance down without uninstalling. Leave false (the default) for community nodes to load and execute. n8n defaults this to false; when false the env var is omitted entirely so n8n's own default applies."
  type        = bool
  default     = false
}

# n8n defaults that n8n 3.0 changed
# n8n 2.x warned on every pod start that the defaults behind these four variables
# would be reduced or flipped in a future version, and asked operators to set
# them explicitly to keep the n8n 2.x behavior (see DeprecationService in
# packages/cli/src/deprecation/deprecation.service.ts).
#
# n8n 3.0 made those changes, and all four default to null: the module
# leaves them at whatever n8n decides and exposes the lever rather than freezing
# n8n 2.x's value on every deployment's behalf. Setting one of them is an
# operator saying "my workflows need this", which is a claim the module cannot
# make for them. The task timeout used to be pinned at 300 here; it follows n8n
# now, like the other three, so callers who need longer Code node tasks set it.

variable "n8n_task_runner_timeout" {
  description = "Seconds a Code node task may run in a task runner before n8n aborts it (N8N_RUNNERS_TASK_TIMEOUT). Null (the default) uses n8n's default: 60 seconds on n8n 3.x. Raise it for long-running tasks. n8n_task_runner_request_timeout is different: it is how long n8n waits for a runner to accept a task."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_task_runner_timeout == null ? true : var.n8n_task_runner_timeout > 0
    error_message = "n8n_task_runner_timeout must be greater than 0 seconds, or null to use n8n's default."
  }
}

variable "n8n_unverified_packages_enabled" {
  description = "Allows installing community packages that n8n has not verified (N8N_UNVERIFIED_PACKAGES_ENABLED). Null (the default) uses n8n's default, which is false from n8n 3.0; n8n 3.x also stops loading unverified packages that are already installed. Set to true to keep installing and loading them."
  type        = bool
  default     = null
}

variable "n8n_compression_max_decompressed_size_bytes" {
  description = "Largest decompressed payload the Compression node will produce, in bytes. Maps to N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES. Null (the default) omits the env var so n8n's own default applies: 2 GiB (2147483648) in n8n 2.x, 256 MiB (268435456) from n8n 3.0. This is a zip-bomb limit, so the reduction is a hardening rather than a regression; set this only if workflows genuinely decompress archives larger than n8n's default allows, and set it to the value those workflows need rather than to the old default."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_compression_max_decompressed_size_bytes == null ? true : var.n8n_compression_max_decompressed_size_bytes > 0
    error_message = "n8n_compression_max_decompressed_size_bytes must be greater than 0 bytes when set."
  }
}

variable "n8n_compression_max_zip_entries" {
  description = "Largest number of entries the Compression node will extract from one archive. Maps to N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES. Null (the default) omits the env var so n8n's own default applies: 5000 in n8n 2.x, 1000 from n8n 3.0. Like n8n_compression_max_decompressed_size_bytes this is a zip-bomb limit, so the reduction hardens rather than breaks; set it only for workflows that genuinely process archives with more entries than n8n's default allows."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_compression_max_zip_entries == null ? true : var.n8n_compression_max_zip_entries > 0
    error_message = "n8n_compression_max_zip_entries must be greater than 0 entries when set."
  }
}

# OpenTelemetry tracing
# Wired to N8N_OTEL_* env vars on the n8n Helm release's env.shared map,
# which reaches every n8n container (main, worker, webhook processor). This
# matches the n8n OpenTelemetry docs' queue-mode requirement:
# https://docs.n8n.io/hosting/logging-monitoring/opentelemetry/
#
# The collector / Jaeger receiver itself is intentionally out of scope for this
# module — deploy it via a separate Terraform module (or directly) and point
# n8n_otel_exporter_otlp_endpoint at it.
#
# When n8n_otel_enabled = false (the default), no N8N_OTEL_* env vars are
# emitted at all and the OpenTelemetry SDK is not loaded. The individual tuning
# variables (endpoint, headers, service name, sample rate, span inclusion,
# outbound injection, production-only filtering) default to null — when an
# individual value is null the corresponding env var is omitted entirely so
# n8n's own default applies. Only set the values you actually need to override.

variable "n8n_otel_enabled" {
  description = "Master switch for n8n's OpenTelemetry workflow + node tracing. When true, the module sets N8N_OTEL_ENABLED=true on all n8n containers (main, worker, webhook processor) via the Helm release's env.shared map. When false (the default), no OpenTelemetry env vars are emitted and the SDK is not loaded. The OpenTelemetry collector / Jaeger receiver is out of scope for this module — deploy it separately and point n8n_otel_exporter_otlp_endpoint at it. See <https://docs.n8n.io/hosting/logging-monitoring/opentelemetry/> for the underlying n8n contract."
  type        = bool
  default     = false
}

variable "n8n_otel_exporter_otlp_endpoint" {
  description = "Base URL of the OTLP HTTP endpoint to export traces to (e.g. <http://otel-collector.observability.svc.cluster.local:4318> for an in-cluster collector). When set, maps to N8N_OTEL_EXPORTER_OTLP_ENDPOINT. n8n appends /v1/traces to this value internally, so point at the base URL, not the traces path. Leave null to use n8n's default (<http://localhost:4318>), which only works if a sidecar collector is colocated in each n8n pod (this module does not deploy one). Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null

  # Null-safe ternary (see n8n_otel_traces_sample_rate for the Terraform 1.9.x
  # short-circuit rationale): only validate the scheme when a value is set.
  validation {
    condition = var.n8n_otel_exporter_otlp_endpoint == null ? true : (
      startswith(var.n8n_otel_exporter_otlp_endpoint, "http://") ||
      startswith(var.n8n_otel_exporter_otlp_endpoint, "https://")
    )
    error_message = "n8n_otel_exporter_otlp_endpoint must be a base URL starting with http:// or https:// (n8n appends /v1/traces itself), or null to use n8n's default."
  }
}

variable "n8n_otel_exporter_otlp_headers" {
  description = "Comma-separated key=value pairs sent as HTTP headers with each OTLP request, for example `authorization=Bearer <token>,x-tenant=acme` (N8N_OTEL_EXPORTER_OTLP_HEADERS). The value is stored in plain text in Terraform state, the Helm release and the n8n ConfigMaps, so for credentials use n8n_otel_exporter_otlp_headers_secret_ref instead. The two are mutually exclusive. Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null
  sensitive   = true
}

variable "n8n_otel_exporter_otlp_headers_secret_ref" {
  description = "Existing Kubernetes Secret in the n8n namespace that holds the OTLP header string, in the same format as n8n_otel_exporter_otlp_headers. key defaults to \"headers\". The value stays out of Terraform state and the Helm release. Mutually exclusive with n8n_otel_exporter_otlp_headers. The module does not check the Secret: a missing key shows up as a pod in CreateContainerConfigError. Ignored when n8n_otel_enabled = false."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.n8n_otel_exporter_otlp_headers_secret_ref != null ? var.n8n_otel_exporter_otlp_headers == null : true
    error_message = "Set at most one of n8n_otel_exporter_otlp_headers and n8n_otel_exporter_otlp_headers_secret_ref: both map to N8N_OTEL_EXPORTER_OTLP_HEADERS."
  }

  validation {
    condition = (
      var.n8n_otel_exporter_otlp_headers_secret_ref == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_otel_exporter_otlp_headers_secret_ref.name))
      && length(var.n8n_otel_exporter_otlp_headers_secret_ref.name) <= 253
    )
    error_message = "n8n_otel_exporter_otlp_headers_secret_ref.name must be a DNS-1123 subdomain of 253 characters or fewer, which is what Kubernetes requires of a Secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric (e.g. \"n8n-otel-headers\")."
  }

  validation {
    condition = (
      var.n8n_otel_exporter_otlp_headers_secret_ref == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers")))
      && length(coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers")) <= 253
      && !contains([".", ".."], coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers"))
      && !startswith(coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers"), "..")
    )
    error_message = "n8n_otel_exporter_otlp_headers_secret_ref.key must be a valid Secret key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only, and not \".\", \"..\" or a name starting with \"..\", which Kubernetes rejects."
  }
}

variable "n8n_otel_exporter_service_name" {
  description = "Value of the service.name resource attribute on exported spans. Maps to N8N_OTEL_EXPORTER_SERVICE_NAME. Leave null to use n8n's default ('n8n'). Set this to differentiate multiple n8n deployments sending traces to the same collector (e.g. 'n8n-prod', 'n8n-staging'). Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null
}

variable "n8n_otel_traces_sample_rate" {
  description = "Fraction of traces to export, between 0 and 1 inclusive. Maps to N8N_OTEL_TRACES_SAMPLE_RATE. n8n uses a trace-ID-ratio sampler, so the same trace ID is either fully sampled or fully dropped across all spans. Leave null to use n8n's default (1.0 — every trace exported). Lower for high-volume installs where the collector or backend can't handle every workflow execution as a trace. Ignored when n8n_otel_enabled = false."
  type        = number
  default     = null

  # Use a ternary rather than `null || numeric_op` here: Terraform 1.9.x
  # eagerly evaluates both sides of the logical OR during validation, so the
  # `null >= 0` branch errors with 'argument must not be null.' even when
  # the variable is null. Ternaries DO short-circuit, so wrapping the numeric
  # comparison in `var == null ? true : (...)` keeps the null path entirely
  # off the numeric-op branch.
  validation {
    condition = var.n8n_otel_traces_sample_rate == null ? true : (
      var.n8n_otel_traces_sample_rate >= 0 && var.n8n_otel_traces_sample_rate <= 1
    )
    error_message = "n8n_otel_traces_sample_rate must be between 0 and 1 inclusive, or null to use n8n's default."
  }
}

variable "n8n_otel_traces_include_node_spans" {
  description = "Whether to emit a node.execute span for each node execution. Maps to N8N_OTEL_TRACES_INCLUDE_NODE_SPANS. Leave null to use n8n's default (true — one span per node per execution). Set to false to export workflow-level spans only — a common volume-reduction lever for workflows with many small nodes. Ignored when n8n_otel_enabled = false."
  type        = bool
  default     = null
}

variable "n8n_otel_traces_inject_outbound" {
  description = "Whether n8n's HTTP-helper-based nodes (HTTP Request and similar) inject W3C traceparent / tracestate headers into outbound requests. Maps to N8N_OTEL_TRACES_INJECT_OUTBOUND. Leave null to use n8n's default (true — propagate context to downstream services). Set to false when calling external systems that misbehave on unexpected headers, or when you don't want trace context leaving your boundary. Ignored when n8n_otel_enabled = false."
  type        = bool
  default     = null
}

variable "n8n_otel_traces_production_only" {
  description = "Whether to export traces for production workflow executions only. Maps to N8N_OTEL_TRACES_PRODUCTION_ONLY. Leave null to use n8n's default (true — only production executions are traced). Set to false to also trace manual/test executions run from the editor, which helps while developing instrumentation but is noisy in production. Ignored when n8n_otel_enabled = false."
  type        = bool
  default     = null
}

# Log streaming (n8n Enterprise)
# Declaratively provisions log streaming destinations from environment
# variables using n8n's settings-env-vars activation pattern (n8n >= 2.19.0):
# https://docs.n8n.io/hosting/configuration/settings-env-vars/
#
# When n8n_log_streaming_managed_by_env = true, n8n reapplies the destinations
# from N8N_LOG_STREAMING_DESTINATIONS on every startup and locks the Log
# Streaming UI read-only. When false (the default), n8n ignores the env vars
# entirely and destinations are managed in the UI as usual. The feature itself
# is gated by the n8n Enterprise license (var.n8n_license_key) — the license
# must include the log streaming entitlement.

variable "n8n_log_streaming_managed_by_env" {
  description = "Manage n8n's Enterprise log streaming destinations from environment variables instead of the UI. Maps to N8N_LOG_STREAMING_MANAGED_BY_ENV. When true, n8n applies n8n_log_streaming_destinations on every startup and locks the Log Streaming UI controls read-only. When false (the default), no log streaming env vars are emitted and destinations stay UI-managed; flipping back to false keeps the last applied destinations but restores UI write access. Requires n8n >= 2.19.0 and an Enterprise license that includes log streaming. See <https://docs.n8n.io/log-streaming/> for the underlying n8n contract."
  type        = bool
  default     = false
}

variable "n8n_log_streaming_destinations" {
  description = "Log streaming destinations, JSON-encoded into N8N_LOG_STREAMING_DESTINATIONS. Each entry sets type to webhook, syslog or sentry, plus the fields n8n documents at https://docs.n8n.io/log-streaming/#configure-using-environment-variables. The value is stored in plain text in Terraform state, the Helm release and the n8n ConfigMaps, credentials included. Ignored when n8n_log_streaming_managed_by_env = false. See docs/observability.md."
  type        = any
  default     = []
  nullable    = false
  sensitive   = true

  validation {
    condition     = can([for d in var.n8n_log_streaming_destinations : d]) && !can(tostring(var.n8n_log_streaming_destinations))
    error_message = "n8n_log_streaming_destinations must be a list of destination objects (not a string — the module JSON-encodes it for you)."
  }

  validation {
    # Guarded with can() so a non-list value fails this validation cleanly
    # (via the list-shape validation above) instead of hard-erroring the
    # `for` expression during evaluation.
    condition = can([for d in var.n8n_log_streaming_destinations : d]) ? alltrue([
      for d in var.n8n_log_streaming_destinations :
      contains(["webhook", "syslog", "sentry"], try(d.type, "missing"))
    ]) : false
    error_message = "Each n8n_log_streaming_destinations entry must be an object with type set to one of: webhook, syslog, sentry."
  }
}

variable "n8n_extra_env" {
  description = "Extra environment variables for all n8n pods, as a list of { name, value } objects, for example [{name = \"N8N_DEFAULT_LOCALE\", value = \"de\"}]. Names must be unique. Names the module or chart manages are rejected at plan time, including the DB_, QUEUE_, N8N_RUNNERS_, N8N_EXTERNAL_STORAGE_S3_, N8N_MULTI_MAIN_ and AWS_ prefixes; use the dedicated inputs for those. Do not put secrets here: values are stored in plain text in Terraform state and in ConfigMaps. Kubernetes does not expand $(VAR) references in the values."
  type = list(object({
    name  = string
    value = string
  }))
  default  = []
  nullable = false

  validation {
    condition     = alltrue([for e in var.n8n_extra_env : e.name != "" && e.name == trimspace(e.name)])
    error_message = "Each n8n_extra_env entry must have a non-empty name with no leading or trailing whitespace. Whitespace-padded names would bypass the duplicate and module-managed guards while rendering as a distinct, ignored env var."
  }

  validation {
    condition     = length(distinct([for e in var.n8n_extra_env : e.name])) == length(var.n8n_extra_env)
    error_message = "n8n_extra_env contains duplicate names; each environment variable may be set only once."
  }

  validation {
    condition = alltrue([
      for e in var.n8n_extra_env : !(
        contains(local.n8n_managed_env_names, e.name) ||
        anytrue([for p in local.n8n_managed_env_prefixes : startswith(e.name, p)])
      )
    ])
    error_message = "n8n_extra_env must not set module-managed variables. Reserved: any name starting with one of ${join(", ", local.n8n_managed_env_prefixes)} (connection/queue/runner/storage/topology/AWS families), plus the exact names ${join(", ", local.n8n_managed_env_names)}. These either feed this module's own env.shared merge(), which resolves a duplicate key last-wins, or are computed by the chart itself, whose render fails outright on a collision (chart 2.0's n8n.validateEnv). Use the dedicated module inputs (e.g. n8n_log_level, n8n_metrics_enabled) instead. For execution timeouts and pruning use n8n_execution_timeout, n8n_execution_timeout_max, n8n_pruning_enabled, n8n_pruning_max_age and n8n_pruning_max_count; the hard-delete buffer and intervals are fixed by the module on chart 2.0."
  }

  validation {
    condition     = !anytrue([for e in var.n8n_extra_env : contains(local.n8n_deprecated_env_names, e.name)])
    error_message = "n8n_extra_env must not set deprecated n8n variables (${join(", ", local.n8n_deprecated_env_names)}). n8n ignores them and logs a deprecation warning on every start; remove the entry. For WEBHOOK_URL, set n8n_webhook_url instead: the module renders it as N8N_WEBHOOK_URL, and adds WEBHOOK_URL itself whenever the image tags do not prove n8n 2.30.0 or newer, since older images still read it."
  }
}

variable "n8n_extra_ca_pem" {
  description = <<-EOT
    PEM-encoded CA certificates the n8n containers trust for outbound TLS,
    in addition to Node's built-in roots. Use it behind a TLS-inspecting
    proxy or for endpoints signed by a private CA. Certificates only: a
    private key is rejected. Changing it rolls the pods.

    The module mounts the bundle at /etc/n8n-certs/ca-bundle.crt and sets
    NODE_EXTRA_CA_CERTS, so you cannot set that variable, the volume name
    "ca-bundle" or that mount path yourself while this is set.

    The task runner sidecar does not get the bundle. Set HTTP_PROXY,
    HTTPS_PROXY and NO_PROXY through n8n_extra_env. See docs/tls-proxy.md.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : can(regex("-----BEGIN CERTIFICATE-----\\s*[A-Za-z0-9+/=][A-Za-z0-9+/=\\s]*-----END CERTIFICATE-----", var.n8n_extra_ca_pem))
    error_message = "n8n_extra_ca_pem must contain at least one PEM-encoded certificate: a -----BEGIN CERTIFICATE----- line, non-empty base64 content, and a matching -----END CERTIFICATE----- line."
  }

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : !can(regex("PRIVATE KEY-----", var.n8n_extra_ca_pem))
    error_message = "n8n_extra_ca_pem must contain certificates only; remove any private key block."
  }

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : !contains([for volume in var.n8n_extra_volumes : volume.name], "ca-bundle")
    error_message = "n8n_extra_ca_pem reserves the volume name \"ca-bundle\" while set. Rename or remove the conflicting n8n_extra_volumes entry."
  }

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : !contains([for mount in var.n8n_extra_volume_mounts : mount.mount_path], "/etc/n8n-certs/ca-bundle.crt")
    error_message = "n8n_extra_ca_pem reserves the mount path \"/etc/n8n-certs/ca-bundle.crt\" while set. Move or remove the conflicting n8n_extra_volume_mounts entry."
  }
}

# ── Credential overwrites ────────────────────────────────────────────────────

variable "n8n_credentials_overwrite_secret_ref" {
  description = <<-EOT
    Existing Kubernetes Secret in var.namespace that holds n8n credential
    overwrite JSON. key defaults to "credentials-overwrite.json". The module
    mounts the key read-only on every n8n pod and sets
    CREDENTIALS_OVERWRITE_DATA_FILE. It never reads the JSON.

    n8n reads the file at startup. After you change the Secret, restart
    n8n-main, n8n-worker and n8n-webhook-processor yourself.

    While this is set, you cannot set CREDENTIALS_OVERWRITE_DATA or
    CREDENTIALS_OVERWRITE_DATA_FILE in n8n_extra_env, or use the volume name
    "credentials-overwrite" or the mount path
    "/etc/n8n/credentials-overwrite". See docs/secrets.md.
  EOT

  type = object({
    name = string
    key  = optional(string, "credentials-overwrite.json")
  })
  default = null

  validation {
    condition = (
      var.n8n_credentials_overwrite_secret_ref == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_credentials_overwrite_secret_ref.name))
      && length(var.n8n_credentials_overwrite_secret_ref.name) <= 253
    )
    error_message = "n8n_credentials_overwrite_secret_ref.name must be a DNS-1123 subdomain of 253 characters or fewer, which is what Kubernetes requires of a Secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric, with no empty label (e.g. \"n8n-credentials-overwrite\")."
  }

  validation {
    condition = (
      var.n8n_credentials_overwrite_secret_ref == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", var.n8n_credentials_overwrite_secret_ref.key))
      && length(var.n8n_credentials_overwrite_secret_ref.key) <= 253
      && !contains([".", ".."], var.n8n_credentials_overwrite_secret_ref.key)
      && !startswith(var.n8n_credentials_overwrite_secret_ref.key, "..")
    )
    error_message = "n8n_credentials_overwrite_secret_ref.key must be a valid Secret key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only, and not \".\", \"..\" or a name starting with \"..\"."
  }

  validation {
    # All three env escape hatches, not just n8n_extra_env: the module's own
    # CREDENTIALS_OVERWRITE_DATA_FILE entry rides on env.shared, which reaches
    # every pod, while n8n_worker_extra_env's env.worker and a pool's
    # extra_env (still the chart's pre-2.0 queueMode.workerGroups[].extraEnv
    # list shape, see worker-pools.tf) are appended after it in worker
    # containers. readEnv prefers CREDENTIALS_OVERWRITE_DATA over the _FILE
    # variant wherever it appears, so a worker-only entry would leave the
    # workers running a different set of credential overwrites from the
    # mains, with nothing to announce it.
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for env in concat(
        var.n8n_extra_env,
        var.n8n_worker_extra_env,
        flatten([for pool in var.n8n_worker_pools : pool.extra_env]),
      ) :
      !contains(["CREDENTIALS_OVERWRITE_DATA", "CREDENTIALS_OVERWRITE_DATA_FILE"], env.name)
    ])
    error_message = "n8n_credentials_overwrite_secret_ref conflicts with CREDENTIALS_OVERWRITE_DATA or CREDENTIALS_OVERWRITE_DATA_FILE in n8n_extra_env, n8n_worker_extra_env or an n8n_worker_pools entry's extra_env. Remove the escape-hatch entry and let the dedicated input set the file path."
  }

  validation {
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for volume in var.n8n_extra_volumes : volume.name != "credentials-overwrite"
    ])
    error_message = "n8n_credentials_overwrite_secret_ref reserves the volume name \"credentials-overwrite\". Rename or remove the conflicting n8n_extra_volumes entry."
  }

  validation {
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for mount in var.n8n_extra_volume_mounts : mount.mount_path != "/etc/n8n/credentials-overwrite"
    ])
    error_message = "n8n_credentials_overwrite_secret_ref reserves the mount path \"/etc/n8n/credentials-overwrite\". Move or remove the conflicting n8n_extra_volume_mounts entry."
  }
}

# ── External Secrets ──────────────────────────────────────────────────────────
# n8n's own External Secrets feature resolves *workflow credential* values from
# an external vault at runtime (Settings -> External Secrets in the n8n UI),
# keeping them out of n8n's Postgres and out from under N8N_ENCRYPTION_KEY.
# This is unrelated to the module's own secrets (DB password, Redis AUTH
# token, encryption key, task runner token, licence key): those stay
# Kubernetes Secrets, unaffected by anything below.
#
# n8n gates the feature behind the feat:externalSecrets licence entitlement
# (@BackendModule in module-registry.ts). Without that entitlement the feature
# is inert regardless of these inputs, so n8n_external_secrets_enabled is an
# explicit opt-out rather than a required guard, and Community-licensed
# deployments can leave both inputs here at their defaults.

variable "n8n_external_secrets_enabled" {
  description = "Whether n8n's own External Secrets module may load. When false, appends \"external-secrets\" to N8N_DISABLED_MODULES, which disables the feature (and its Settings UI) even under a licence that includes it. When true (the default), no env var is emitted and n8n's own default applies: the module stays enabled, but inert on Community licences without the feat:externalSecrets entitlement. This input does not create a vault connection; that remains a manual step in the n8n UI regardless of this setting."
  type        = bool
  default     = true
}

variable "n8n_external_secrets_update_interval" {
  description = "Seconds between n8n re-fetching external secret values from the connected vault, mapped to N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL. Left null (the default) omits the env var so n8n's own default (300 seconds) applies. Ignored while n8n_external_secrets_enabled = false or while no vault connection exists."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_external_secrets_update_interval == null ? true : var.n8n_external_secrets_update_interval > 0
    error_message = "n8n_external_secrets_update_interval must be a positive number of seconds, or null to use n8n's own default."
  }
}

# The AWS grant below is a separate, opt-in layer: it makes n8n's own AWS
# Secrets Manager provider keyless via EKS Pod Identity, so an admin connecting
# that provider in the n8n UI can pick authMethod = autoDetect instead of
# pasting static IAM user keys. It does nothing for the five other providers
# n8n supports (Vault, Infisical, Azure Key Vault, GCP Secrets Manager, 1Password):
# those take their own connection settings the same way, entirely inside n8n,
# and this module has no opinion on them.
#
# n8n's AWS provider calls secretsmanager:ListSecrets with no name, path, or tag
# filter, then reads every name it finds. IAM is therefore the only mechanism
# that limits what a vault connection using this role can read: see the
# GetSecretValue statement and the Deny in aws_iam_policy.external_secrets
# (s3.tf) for how that boundary is enforced.

variable "n8n_external_secrets_aws_enabled" {
  description = "Grants the n8n pod role permission to read the AWS Secrets Manager secrets named in n8n_external_secrets_aws_secret_names, so n8n's External Secrets feature works without static AWS keys. You still connect the AWS Secrets Manager provider in the n8n UI (Settings > External Secrets). Needs n8n_external_secrets_enabled and a license with feat:externalSecrets. See docs/secrets.md."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_external_secrets_aws_secret_names" {
  description = "Names (not ARNs) of the Secrets Manager secrets the n8n pod role may read. Required and non-empty when n8n_external_secrets_aws_enabled = true. Wildcards (* and ?) are rejected, so list every secret by name. Ignored when n8n_external_secrets_aws_enabled = false."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = var.n8n_external_secrets_aws_enabled ? length(var.n8n_external_secrets_aws_secret_names) > 0 : true
    error_message = "n8n_external_secrets_aws_secret_names must name at least one secret when n8n_external_secrets_aws_enabled = true. n8n's AWS provider has no name, path, or tag filter of its own, so IAM is the only boundary on what it can read; an empty list here would leave that boundary wide open rather than closed."
  }

  validation {
    condition     = alltrue([for n in var.n8n_external_secrets_aws_secret_names : !can(regex("[*?]", n))])
    error_message = "n8n_external_secrets_aws_secret_names must be exact secret names, not wildcard patterns. Each name is resolved with data.aws_secretsmanager_secret and used to build the pod role's GetSecretValue statement; a wildcard cannot be resolved to a concrete ARN, and its presence usually means the actual secret ARN's random suffix is unknown, which is also unprovable to not overlap with a secret this grant must never read."
  }
}

# ── KEDA: worker pods ─────────────────────────────────────────────────────────

variable "n8n_worker_keda_min_replicas" {
  description = "Minimum worker replicas. KEDA keeps at least this many workers running when the queue is empty. 0 lets KEDA scale the workers to zero."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.n8n_worker_keda_min_replicas <= var.n8n_worker_keda_max_replicas
    error_message = "n8n_worker_keda_min_replicas must not exceed n8n_worker_keda_max_replicas; KEDA rejects a ScaledObject whose minReplicaCount is above its maxReplicaCount."
  }

  validation {
    condition     = var.n8n_worker_keda_min_replicas == floor(var.n8n_worker_keda_min_replicas) && var.n8n_worker_keda_min_replicas >= 0
    error_message = "n8n_worker_keda_min_replicas must be a whole number of replicas, 0 or greater. 0 is allowed here, unlike the two HPA floors: KEDA scales the worker Deployment to zero natively, and the chart still renders the worker Deployment and ScaledObject because n8n.tf floors queueMode.workerReplicaCount at 1 independently of this value."
  }
}

variable "n8n_worker_keda_max_replicas" {
  description = "Maximum worker replicas KEDA may scale to. Workers compete for the same nodes as the main and webhook pods, and each carries a task runner sidecar, so this ceiling counts against the same node group budget as the two HPA maxima. See README.md → \"Sizing autoscaling against node capacity\"."
  type        = number
  default     = 10
  nullable    = false

  validation {
    condition     = var.n8n_worker_keda_max_replicas == floor(var.n8n_worker_keda_max_replicas) && var.n8n_worker_keda_max_replicas >= 1
    error_message = "n8n_worker_keda_max_replicas must be a whole number of replicas, 1 or greater. KEDA rejects a ScaledObject whose maxReplicaCount is below 1, and a fractional value is not a replica count."
  }
}

variable "n8n_worker_keda_jobs_per_replica" {
  description = "Number of waiting jobs per worker replica used as the KEDA scaling threshold. KEDA targets ceil(queue_depth / jobs_per_replica) replicas."
  type        = number
  default     = 5

  validation {
    condition     = var.n8n_worker_keda_jobs_per_replica == floor(var.n8n_worker_keda_jobs_per_replica) && var.n8n_worker_keda_jobs_per_replica >= 1
    error_message = "n8n_worker_keda_jobs_per_replica must be a whole number of jobs, 1 or greater. KEDA divides the queue depth by this value, so 0 is not a threshold it can act on."
  }
}

variable "n8n_worker_keda_pause" {
  description = "Pauses KEDA autoscaling of the default worker Deployment. While paused, the workers hold their current replica count, or n8n_worker_keda_paused_replica_count if set. Use it for a maintenance window or to drain the queue before a migration. Does not pause n8n_worker_pools, which keep scaling on their own queues."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_worker_keda_paused_replica_count" {
  description = "Replica count the default workers hold while n8n_worker_keda_pause is true. Null (the default) keeps the count they had when paused. 0 stops the workers, so jobs wait in Redis. Ignored, with a plan-time warning, when n8n_worker_keda_pause is false."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_worker_keda_paused_replica_count == null ? true : (var.n8n_worker_keda_paused_replica_count == floor(var.n8n_worker_keda_paused_replica_count) && var.n8n_worker_keda_paused_replica_count >= 0)
    error_message = "n8n_worker_keda_paused_replica_count must be a whole number of 0 or more, or null to freeze workers at their current count."
  }
}

# ── Pod DNS ───────────────────────────────────────────────────────────────────

variable "n8n_dns_config" {
  description = <<-EOT
    Pod DNS settings (`dnsConfig`) for the main, worker and webhook
    processor pods. Null (the default) leaves the Kubernetes defaults in
    place.

    The main use is `ndots: 1`. Kubernetes' default of `ndots:5` makes each
    lookup of a name with fewer than 5 dots, such as an S3 endpoint or an
    in-cluster service FQDN, cost five DNS queries. At high request rates
    that can overload CoreDNS and cause failed requests.

      n8n_dns_config = {
        options = [{ name = "ndots", value = "1" }]
      }

    With `ndots: 1`, single-label names still use the search path, so write
    your own in-cluster service references as FQDNs.

    Nameservers are IPv4 or IPv6 addresses, at most 3. Clusters on
    Kubernetes 1.32 or older reject a search domain of "." or one that
    contains an underscore, even though the plan accepts them. See
    docs/networking.md.
  EOT

  type = object({
    nameservers = optional(list(string))
    searches    = optional(list(string))
    options = optional(list(object({
      name  = string
      value = optional(string)
    })))
  })

  default = null

  # All four guard-style conditions below are written as `guard ? body : true`
  # rather than `guard-inverted || body`, per AGENTS.md's consistency rule: the
  # null guard gates the attribute access structurally rather than relying on
  # short-circuit evaluation.
  validation {
    condition = var.n8n_dns_config == null ? true : (
      length(coalesce(var.n8n_dns_config.nameservers, [])) <= 3
    )
    error_message = "n8n_dns_config.nameservers accepts at most 3 entries: the Kubernetes pod spec rejects more, and the kubelet reports it as a pod-level validation failure rather than a Helm error, which is slow to diagnose."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : alltrue([
      for ns in coalesce(var.n8n_dns_config.nameservers, []) :
      can(cidrhost("${ns}/32", 0)) || can(cidrhost("${ns}/128", 0))
    ])
    error_message = "n8n_dns_config.nameservers entries must each be a plain IPv4 or IPv6 address, without a port, prefix length or hostname. The Kubernetes API server validates each entry as an IP at admission, so a malformed one otherwise surfaces as a rejected pod spec rather than a Helm error."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : (
      length(coalesce(var.n8n_dns_config.searches, [])) <= 32 &&
      length(join(" ", coalesce(var.n8n_dns_config.searches, []))) <= 2048
    )
    error_message = "n8n_dns_config.searches accepts at most 32 entries totalling 2048 characters (the API server measures the list joined by single spaces, as counted here). Clusters older than 1.26, where the ExpandedDNSConfig feature gate was still off by default, cap this far lower at 6 entries and 256 characters, so stay under those if you target one."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : alltrue([
      for s in coalesce(var.n8n_dns_config.searches, []) :
      s == "." || (
        length(trimsuffix(s, ".")) <= 253 &&
        can(regex("^_?[a-z0-9]([-_a-z0-9]*[a-z0-9])?(\\._?[a-z0-9]([-_a-z0-9]*[a-z0-9])?)*\\.?$", s))
      )
    ])
    error_message = "n8n_dns_config.searches entries must each be a lowercase RFC 1123 subdomain of at most 253 characters, with underscores permitted and a bare \".\" or a single trailing dot accepted. This matches Kubernetes' relaxed search-path validation (RelaxedDNSSearchValidation: on by default since 1.33, GA in 1.34); clusters on 1.32 or older validate strictly at admission and additionally reject \".\" and any underscore, so avoid both if you target one. The plan-time check exists because a malformed entry otherwise surfaces as a failed rollout rather than a Helm error."
  }

  # Nested ternaries, the repo's guard shape (see AGENTS.md), rather than
  # `o.name != "ndots" || (o.value != null && ... && tonumber(o.value) <= 15)`.
  # Before Terraform 1.12 the `||` form evaluated every operand, so the
  # comparison still ran on a value the earlier tests had already decided: a
  # non-numeric ndots ("many") became a tonumber error instead of this message,
  # and a valid valueless option such as { name = "edns0" } failed the plan,
  # because `null <= 15` is an error (#175). The floor is now 1.13, so both
  # forms behave the same; the ternary keeps this validation matching the
  # module's other guards.
  validation {
    condition = var.n8n_dns_config == null ? true : alltrue([
      for o in coalesce(var.n8n_dns_config.options, []) :
      o.name != "ndots" ? true : (
        o.value == null ? false : (
          can(regex("^[0-9]+$", o.value)) ? tonumber(o.value) <= 15 : false
        )
      )
    ])
    error_message = "n8n_dns_config: the ndots option must carry a whole number between 0 and 15, written as a string (\"1\", not \"1.5\"). glibc parses ndots with strtol and silently ignores a fractional, non-numeric or out-of-range value, falling back to its default of 1, which looks like the setting worked while leaving resolution behaviour unchanged."
  }
}

# ── Worker pools ──────────────────────────────────────────────────────────────
# n8n's worker pools (alpha) pin a project's executions to a labelled set of
# workers. A worker started with N8N_WORKER_POOL_NAME=<name> stops listening to
# the default `jobs` Bull queue and listens to `jobs-<name>` instead; a project
# assigned to that pool has its executions enqueued there. Mains and webhook
# pods ignore the pool name, so only workers need it.
#
# The upstream Helm chart renders exactly one worker Deployment and exposes
# worker-only env solely through queueMode.workerExtraEnv in chart 1.x
# (env.worker in chart 2.0), so it can express at most a single pool.
# Anything beyond that has to be built outside the chart, which is what
# n8n_worker_pools does: one Deployment and one KEDA ScaledObject
# per entry, alongside the chart's own unlabelled worker deployment.

variable "n8n_worker_extra_env" {
  description = "Extra environment variables for worker pods only, in the same format as n8n_extra_env and with the same rejected names, plus N8N_WORKER_POOL_NAME. It reaches the default workers and every n8n_worker_pools pool; a pool's own extra_env wins on a repeated name. Values are stored in plain text in ConfigMaps, and Kubernetes does not expand $(VAR) references in them."
  type = list(object({
    name  = string
    value = string
  }))
  default  = []
  nullable = false

  validation {
    condition     = alltrue([for e in var.n8n_worker_extra_env : e.name != "" && e.name == trimspace(e.name)])
    error_message = "Each n8n_worker_extra_env entry must have a non-empty name with no leading or trailing whitespace."
  }

  validation {
    condition     = length(distinct([for e in var.n8n_worker_extra_env : e.name])) == length(var.n8n_worker_extra_env)
    error_message = "n8n_worker_extra_env contains duplicate names; each environment variable may be set only once."
  }

  validation {
    # C_IDENTIFIER, which is what Kubernetes requires of an env var name. Without
    # this a name like "my-var" or "2FA" plans clean and is rejected only when
    # the API server admits the pod template, which surfaces as a failed Helm
    # release rather than as a bad input. Applied to this input and to the pool
    # extra_env because both are new here; n8n_extra_env is deliberately left
    # alone, since tightening an input callers already use would turn a working
    # configuration into a plan-time failure on upgrade.
    condition     = alltrue([for e in var.n8n_worker_extra_env : can(regex("^[A-Za-z_][A-Za-z0-9_]*$", e.name))])
    error_message = "Each n8n_worker_extra_env name must be a valid Kubernetes environment variable name: letters, digits and underscores only, not starting with a digit (for example N8N_LOG_LEVEL). Hyphens, dots and leading digits are rejected by the API server when the pod template is admitted."
  }

  validation {
    condition = alltrue([
      for e in var.n8n_worker_extra_env : !(
        contains(local.n8n_managed_env_names, e.name) ||
        anytrue([for p in local.n8n_managed_env_prefixes : startswith(e.name, p)])
      )
    ])
    error_message = "n8n_worker_extra_env must not set module-managed variables. Reserved: any name starting with one of ${join(", ", local.n8n_managed_env_prefixes)}, plus the exact names ${join(", ", local.n8n_managed_env_names)}. Use the dedicated module inputs instead. For execution timeouts and pruning use n8n_execution_timeout, n8n_execution_timeout_max, n8n_pruning_enabled, n8n_pruning_max_age and n8n_pruning_max_count; the hard-delete buffer and intervals are fixed by the module on chart 2.0."
  }

  validation {
    condition     = !anytrue([for e in var.n8n_worker_extra_env : contains(local.n8n_deprecated_env_names, e.name)])
    error_message = "n8n_worker_extra_env must not set deprecated n8n variables (${join(", ", local.n8n_deprecated_env_names)}). n8n ignores them and logs a deprecation warning on every start; remove the entry. For WEBHOOK_URL, set n8n_webhook_url instead: the module renders it as N8N_WEBHOOK_URL, and adds WEBHOOK_URL itself whenever the image tags do not prove n8n 2.30.0 or newer, since older images still read it."
  }
}

variable "n8n_worker_pools" {
  description = "Early alpha, subject to change without notice. Labelled worker pools that run beside the default workers. Each entry creates a worker Deployment and a KEDA ScaledObject that scales on the pool's own `jobs-<name>` queue. Needs a chart that renders queueMode.workerGroups, which no released chart does yet: the plan fails unless n8n_chart_version is a `preview.*` prerelease or you set n8n_worker_pools_chart_verified. A pool's extra_env rejects the same names as n8n_worker_extra_env. See examples/worker-pools/README.md."
  type = list(object({
    name         = string
    min_replicas = optional(number, 1)
    max_replicas = optional(number, 5)

    # Null inherits the module-wide worker setting of the same name.
    concurrency    = optional(number, null)
    cpu_request    = optional(string, null)
    cpu_limit      = optional(string, null)
    memory_request = optional(string, null)
    memory_limit   = optional(string, null)

    # Extra env for this pool's workers only, on top of what every worker gets.
    extra_env = optional(list(object({
      name  = string
      value = string
    })), [])
  }))
  default  = []
  nullable = false

  validation {
    # 43, not the chart schema's 53: helm_release.n8n fixes the release name to
    # "n8n", so the chart names the pool's ScaledObject n8n-worker-<name> and
    # fails the render when that exceeds KEDA's 54-character cap. The schema's
    # 53 only holds for a release name short enough to leave room, which this
    # module's is not.
    condition     = alltrue([for p in var.n8n_worker_pools : can(regex("^[a-z0-9]([a-z0-9-]{0,41}[a-z0-9])?$", p.name))])
    error_message = "Each n8n_worker_pools name must be 1-43 characters of lowercase letters, digits and hyphens, starting and ending with a letter or digit. Uppercase and underscores are rejected by n8n's own schema (for example \"ITop\" or \"sec_team\" are invalid; use \"itop\" and \"sec-team\"). This is enforced here because n8n only logs a warning for a bad name and then starts the worker on the default queue anyway, so the pod reports healthy while serving the wrong jobs. The 43-character ceiling comes from KEDA: the chart names the pool's ScaledObject n8n-worker-<name>, KEDA caps that at 54 characters (it doubles as a label value and as part of the generated HPA's name), and the chart fails the render past it. A value that passes here but not there fails at apply instead of at plan."
  }

  validation {
    condition     = alltrue([for p in var.n8n_worker_pools : p.name != "default"])
    error_message = "\"default\" is not a usable n8n_worker_pools name. A pool called \"default\" would listen to a queue literally named `jobs-default`, which is a separate queue from the unlabelled default `jobs` queue and would not receive the work you expect. The chart's own worker deployment already serves the default queue; size it with n8n_worker_keda_min_replicas and n8n_worker_keda_max_replicas instead."
  }

  validation {
    condition     = length(distinct([for p in var.n8n_worker_pools : p.name])) == length(var.n8n_worker_pools)
    error_message = "n8n_worker_pools contains duplicate pool names. Each pool maps to one Deployment and one queue, so a repeated name would collide on both."
  }

  validation {
    condition     = alltrue([for p in var.n8n_worker_pools : p.min_replicas <= p.max_replicas])
    error_message = "Each n8n_worker_pools entry must have min_replicas <= max_replicas; KEDA rejects a ScaledObject whose minReplicaCount is above its maxReplicaCount."
  }

  validation {
    condition = alltrue([
      for p in var.n8n_worker_pools :
      p.min_replicas == floor(p.min_replicas) && p.min_replicas >= 0 &&
      p.max_replicas == floor(p.max_replicas) && p.max_replicas >= 1
    ])
    error_message = "Each n8n_worker_pools entry needs whole-number replica bounds, with min_replicas >= 0 and max_replicas >= 1. KEDA scales a pool to zero natively, so 0 is a valid floor. A job routed to a parked pool waits on that pool's queue and KEDA scales it up, measured at 0 to 1 within one 15-second polling interval; it does not fall back to the default queue. The one caveat is bootstrap: n8n only offers a pool for assignment while at least one of its workers is registered, so a brand-new pool declared at 0 cannot be assigned to any project and therefore never receives work. Start a new pool at min_replicas = 1, assign its projects, then lower it to 0; the assignment is stored and outlives the pods."
  }

  validation {
    condition     = alltrue([for p in var.n8n_worker_pools : p.concurrency == null ? true : (p.concurrency == floor(p.concurrency) && p.concurrency >= 1)])
    error_message = "n8n_worker_pools concurrency must be a whole number of concurrent jobs, 1 or greater, or null to inherit n8n_worker_concurrency."
  }

  validation {
    # Mirrors n8n_execution_concurrency_limit's own cross-check against
    # n8n_worker_concurrency above: hosted here, not there, for the same
    # reason (a validation cycle). A pool's concurrency maps to the same
    # --concurrency flag as n8n_worker_concurrency (queueMode.workerGroups[].
    # concurrency vs. queueMode.workerConcurrency), so n8n ignores it exactly
    # as it ignores the module-wide flag whenever n8n_execution_concurrency_limit
    # is not -1; a pool's own concurrency would be silently dropped otherwise.
    condition     = alltrue([for p in var.n8n_worker_pools : p.concurrency != null ? var.n8n_execution_concurrency_limit == -1 : true])
    error_message = "An n8n_worker_pools entry sets concurrency while n8n_execution_concurrency_limit is not -1: n8n takes every worker's concurrency, pool or not, from n8n_execution_concurrency_limit (executions.concurrency.productionLimit) whenever it is set to anything other than -1, and ignores a pool's own concurrency (queueMode.workerGroups[].concurrency) exactly as it ignores n8n_worker_concurrency (queueMode.workerConcurrency) in that case. Leave n8n_execution_concurrency_limit at -1 while any pool sets concurrency, or clear the pool's concurrency (leave it null) to control it through n8n_execution_concurrency_limit instead."
  }

  validation {
    # Reads n8n_managed_env_names_base, not n8n_managed_env_names: the latter
    # also depends on var.n8n_worker_pools (locals.tf), and this validation
    # lives on var.n8n_worker_pools itself, so referencing it here would be a
    # validation cycle. The pool-sets-its-own-concurrency reservation that
    # n8n_managed_env_names adds on top is instead checked directly below,
    # reading var.n8n_worker_pools with no local in between.
    condition = alltrue(flatten([
      for p in var.n8n_worker_pools : [
        for e in p.extra_env : !(
          contains(local.n8n_managed_env_names_base, e.name) ||
          anytrue([for pre in local.n8n_managed_env_prefixes : startswith(e.name, pre)]) ||
          e.name == "N8N_WORKER_POOL_NAME"
        )
      ]
    ]))
    error_message = "n8n_worker_pools extra_env must not set module-managed variables, and must not set N8N_WORKER_POOL_NAME: that name is owned by the pool's own `name` attribute, and overriding it would put the pool's workers on a different queue than the one this module creates a scaler for."
  }

  validation {
    # The pool-concurrency disjunct of n8n_managed_env_names (locals.tf),
    # checked here instead of through that local for the same validation-cycle
    # reason as the extra_env check above. A pool's own concurrency renders
    # queueMode.workerGroups[].concurrency, which trips the same
    # n8n.userEnv-wide worker-concurrency validation as n8n_worker_concurrency
    # (see the N8N_CONCURRENCY_PRODUCTION_LIMIT entry in
    # n8n_managed_env_names_base's comment), so once any pool sets
    # concurrency, no pool's own extra_env may set the name either -- not just
    # the pool that set it.
    condition = anytrue([for p in var.n8n_worker_pools : p.concurrency != null]) ? !anytrue(flatten([
      for p in var.n8n_worker_pools : [
        for e in p.extra_env : e.name == "N8N_CONCURRENCY_PRODUCTION_LIMIT"
      ]
    ])) : true
    error_message = "An n8n_worker_pools entry's extra_env sets N8N_CONCURRENCY_PRODUCTION_LIMIT while an n8n_worker_pools entry (any of them) sets concurrency: that renders queueMode.workerGroups[].concurrency, which the chart's worker-concurrency validation treats the same as queueMode.workerConcurrency, and n8n.validateEnv rejects the whole render on the literal duplicate. Clear the pool's concurrency to control it through this extra_env entry instead, or remove the entry."
  }

  validation {
    condition = !anytrue(flatten([
      for p in var.n8n_worker_pools : [
        for e in p.extra_env : contains(local.n8n_deprecated_env_names, e.name)
      ]
    ]))
    error_message = "n8n_worker_pools extra_env must not set deprecated n8n variables (${join(", ", local.n8n_deprecated_env_names)}). n8n ignores them and logs a deprecation warning on every start; remove the entry. For WEBHOOK_URL, set n8n_webhook_url instead: the module renders it as N8N_WEBHOOK_URL, and adds WEBHOOK_URL itself whenever the image tags do not prove n8n 2.30.0 or newer, since older images still read it."
  }

  validation {
    # Same grammar the module-wide n8n_worker_cpu_* inputs enforce, for the same
    # reason and then one more. A pool quantity scaling.tf cannot read makes
    # local.n8n_cpu_requests_readable false, and that local gates the whole peak
    # figure, so one unparseable pool silences
    # check.autoscaling_maxima_fit_node_group_capacity for main, worker and
    # webhook too, not only for the pool that carries it.
    condition = alltrue(flatten([
      for p in var.n8n_worker_pools : [
        for q in [p.cpu_request, p.cpu_limit] :
        q == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", q))
      ]
    ]))
    error_message = "Each n8n_worker_pools cpu_request and cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"), or null to inherit n8n_worker_cpu_request / n8n_worker_cpu_limit. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted, because the node-capacity model in scaling.tf reads these and a quantity it cannot parse silences the capacity check for the whole release."
  }

  validation {
    condition = alltrue(flatten([
      for p in var.n8n_worker_pools : [
        for q in [p.memory_request, p.memory_limit] :
        q == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", q))
      ]
    ]))
    error_message = "Each n8n_worker_pools memory_request and memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null to inherit n8n_worker_memory_request / n8n_worker_memory_limit. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }

  validation {
    # The same check n8n_extra_env and n8n_worker_extra_env make on their own
    # lists, applied per pool so the three inputs behave alike. The padded case
    # matters as much as the empty one: a name like " N8N_ENCRYPTION_KEY " is not
    # an exact match for anything in local.n8n_managed_env_names, so it slips
    # past the reserved-name guard below and past the duplicate check, then
    # renders as a distinct env var Kubernetes rejects at apply.
    condition = alltrue(flatten([
      for p in var.n8n_worker_pools : [
        for e in p.extra_env : e.name != "" && e.name == trimspace(e.name)
      ]
    ]))
    error_message = "n8n_worker_pools extra_env entries must each have a non-empty name with no leading or trailing whitespace. A padded name would bypass the duplicate and module-managed guards while rendering as a distinct, ignored env var."
  }

  validation {
    condition = alltrue([
      for p in var.n8n_worker_pools :
      length(distinct([for e in p.extra_env : e.name])) == length(p.extra_env)
    ])
    error_message = "An n8n_worker_pools entry has duplicate extra_env names. Within one pool each variable may be set once; a repeat is silently dropped by the last-wins merge rather than reported."
  }

  validation {
    # Same C_IDENTIFIER rule n8n_worker_extra_env enforces, for the same reason:
    # an invalid name is caught by the API server when the pod template is
    # admitted, which surfaces as a failed Helm release rather than a bad input.
    condition = alltrue(flatten([
      for p in var.n8n_worker_pools : [
        for e in p.extra_env : can(regex("^[A-Za-z_][A-Za-z0-9_]*$", e.name))
      ]
    ]))
    error_message = "Each n8n_worker_pools extra_env name must be a valid Kubernetes environment variable name: letters, digits and underscores only, not starting with a digit (for example N8N_LOG_LEVEL). Hyphens, dots and leading digits are rejected by the API server when the pod template is admitted."
  }
}

variable "n8n_worker_pools_chart_verified" {
  description = "Confirms that the chart at n8n_chart_version renders queueMode.workerGroups. Needed when n8n_worker_pools is set and the chart version is not a prerelease that starts with \"preview.\" (such as 2.0.0-preview.workerpools.1), for example for a chart you built with the feature and serve from a private mirror. Nothing re-checks it when n8n_chart_version changes: an older chart accepts the pools and renders nothing. See examples/worker-pools/README.md."
  type        = bool
  default     = false
  nullable    = false
}
