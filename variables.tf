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
  description = "Value of the aws-apn-id tag added to every taggable AWS resource this module creates, and applied by the AWS Load Balancer Controller to the load balancers it creates and by the EBS CSI driver to the volumes it provisions. AWS Partner Revenue Measurement uses it to attribute their AWS spend to n8n as usage data. This input owns the tag: an aws-apn-id key in tags is ignored. Set to an empty string to remove the tag from the resources Terraform manages and stop new load balancers and volumes receiving it; EBS volumes that already exist keep it."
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
  description = "Extra fully-qualified hostnames n8n should answer on, beyond n8n_domain. Added to the module-issued ACM certificate as subject alternative names and given a Route 53 validation record each. Requires the Route 53 path (route53_zone_id set); with a caller-supplied certificate_arn the module cannot add names to a certificate it did not issue, and a plan-time warning says so. With create_ingress = true each name also gets an alias A-record and an Ingress rule, so the module routes it end to end. With create_ingress = false the certificate still covers every name and every name is still validated: consume it through the certificate_arn output and attach it to your own Ingress resources, as examples/split-ingress does. n8n_domain stays canonical: it is the host the module sets editor.url to, and what n8n_additional_domains is defined against. Every name must live in the hosted zone given by route53_zone_id, since that is the zone all validation and alias records are written to. A name outside it fails the apply when Route 53 rejects the record as not permitted in the zone. Names in a second hosted zone need their own certificate and records, which the caller owns. Names are normalized to lowercase before use: ACM and Kubernetes both store them that way, and DNS is case-insensitive. Standard DNS limits apply to every entry: 253 characters in total, 63 per dot-separated label."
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
  description = "ARN of an IAM policy to attach as the permissions boundary on every IAM role this module creates: the EKS cluster role, the EKS node role, the S3 Pod Identity role, the AWS Load Balancer Controller role, the Cluster Autoscaler role, the EBS CSI driver role, and the RDS Enhanced Monitoring role (that last one only exists when create_database = true). Many organizations enforce an SCP or IAM policy that requires every role created in-account to carry a permissions boundary; set this to satisfy that control. Missing even one role is enough for the apply to fail in such an account, so the propagation test asserts on all seven by name rather than on a hand-kept list. Leave null (the default) and every role is created without a boundary, exactly as before this input existed."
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
  description = "When true (the default), the module creates its own EKS cluster, node group, node IAM role, and Pod Identity Agent addon. Set to false to deploy onto an existing cluster named by existing_eks_cluster_name instead, e.g. one a platform team already provisions and runs company-wide. On that path the module still creates everything it always has around n8n itself (RDS, Redis, S3, the namespace, IAM roles and Pod Identity associations for n8n and the controllers it installs), it just stops owning the cluster and node group underneath all of that. Gated with count and a moved block, same pattern as create_database and create_s3_bucket. The EBS CSI driver addon and default gp3 StorageClass (modules/controllers/storage.tf) are gated separately, on their own create_ebs_csi input, since a shared existing cluster may already run a CSI driver while a freshly created one never does."
  type        = bool
  default     = true
  nullable    = false
}

variable "existing_eks_cluster_name" {
  description = "Name of the existing EKS cluster to deploy onto. Required, and read with data.aws_eks_cluster, when create_eks = false; ignored when create_eks = true (the default), which check.existing_eks_cluster_name_requires_create_eks_false warns about, since that combination applies cleanly and builds a whole new cluster beside the one you named. The cluster must be in var.vpc_id (enforced with a hard plan-time failure) and must already have the eks-pod-identity-agent addon installed (the AWS provider itself fails the plan if it does not, reading data.aws_eks_addon.existing_pod_identity_agent). Everything else this module cannot verify about the cluster is listed on existing_eks_cluster_prerequisites_confirmed."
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
  description = "Required to be true when create_eks = false. An explicit attestation, not a rubber stamp: setting it to true is a claim that you have personally verified every item below, because none of them is checkable at plan time the way the cluster's Kubernetes version and VPC are. (1) Node capacity: the HPA/KEDA maxima this module computes (scaling.tf) assume the node group it creates itself; on an existing cluster running Karpenter, self-managed ASGs, Fargate, or any topology other than a plain EKS-managed node group, this module cannot see or validate schedulable capacity at all. (2) Cluster Autoscaler auto-discovery tags: aws_eks_node_group.n8n normally carries k8s.io/cluster-autoscaler/<cluster>=owned and k8s.io/cluster-autoscaler/enabled=true; an existing node group has no guarantee of carrying them, and this module cannot tag infrastructure it does not own. (3) API server reachability: this module sets no endpoint_private_access or endpoint_public_access, so it cannot tell you whether the existing cluster's API is reachable from wherever `terraform apply` runs, e.g. a private-only endpoint reachable only from inside the VPC or over a VPN. (4) Naming and identity collisions: the IAM role names, kube-system ServiceAccount names, and Pod Identity associations this module creates for n8n and any install_* controller it installs are not checked against what may already exist on a shared cluster. Storage is deliberately not on this list: create_ebs_csi (default true) lets you opt the EBS CSI addon and gp3 StorageClass out entirely if the existing cluster already provides its own, rather than asking you to merely attest to the risk. Ingress is also not on this list, for the opposite reason: there is currently no toggle that lets create_ingress = true trust an already-working LBC on the existing cluster the way create_ebs_csi trusts an already-working CSI driver -- install_lbc = false is hard-rejected whenever create_ingress = true, full stop, regardless of this attestation. See docs/customer-managed-infrastructure.md's \"create_eks = false + create_ingress = true\" section."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = var.create_eks ? true : var.existing_eks_cluster_prerequisites_confirmed
    error_message = "existing_eks_cluster_prerequisites_confirmed must be true when create_eks = false. Read its full description first: it enumerates four specific things this module cannot verify on infrastructure it does not own."
  }
}

variable "create_ebs_csi" {
  description = "When true (the default), the module installs the aws-ebs-csi-driver addon and a default gp3 StorageClass (modules/controllers/storage.tf), so any PVC-using workload deployed beside n8n has working persistence out of the box. Set to false to skip both, e.g. when create_eks = false and the existing cluster you are deploying onto already runs its own CSI driver and default StorageClass: installing a second aws-ebs-csi-driver addon on a cluster that already has one fails outright rather than degrading gracefully. Also gates the CSI driver's IAM role and its AmazonEBSCSIDriverPolicy attachment (modules/controllers/iam.tf), whose only consumer is the addon's Pod Identity association, so false leaves behind no role that nothing can assume. Independent of create_eks; a freshly created cluster (create_eks = true, the default) never has a CSI driver of its own, so leave this at its default in that case. check.existing_eks_cluster_needs_its_own_storage_toggle warns if create_eks = false and this is still left at its default."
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
  description = "n8n license activation key. The default multi-main topology requires Enterprise with feat:multipleMainInstances; Business is supported with n8n_main_hpa_min_replicas = 1. Get one at https://n8n.io/pricing. Must be null when create_kubernetes_resources = false. Otherwise required unless n8n_license_key_secret_ref points at an existing Kubernetes Secret that already carries it, or n8n_license_cert_secret_ref points at a caller-managed Secret holding an offline license certificate (N8N_LICENSE_CERT) for air-gapped or egress-restricted clusters that cannot reach n8n's license server, in which case leave this null. Setting more than one of the three is rejected at plan time; see n8n_license_key_secret_ref, which owns that validation to avoid a variable-validation dependency cycle among them."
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
  description = "Existing Kubernetes Secret carrying the n8n license key, instead of supplying the value through n8n_license_key. The same topology requirements apply: Enterprise with feat:multipleMainInstances for multi-main, or Business with n8n_main_hpa_min_replicas = 1. name is the Secret's name in var.namespace; key defaults to \"license-key\", matching the chart's own license.existingSecret.key default, and can be overridden if the Secret you already sync uses a different key name. Null (the default) changes nothing: the module keeps writing the value from n8n_license_key into kubernetes_secret.n8n as it always has. The module does not verify that the named Secret exists or carries this key: a typo surfaces only as a pod stuck in CreateContainerConfigError naming the missing key, not as a Terraform error, because reading the Secret's data to check would put the credential back in Terraform state, which defeats the reason this input exists. Mutually exclusive with n8n_license_key and n8n_license_cert_secret_ref. Exactly one of the three must be set, so one can never silently win over the others, and setting none is also rejected since a license credential is otherwise required. With create_kubernetes_resources = false the rule is different: n8n_license_key is rejected, at most one of the two references may be set, and none is accepted, in which case the Helm values name the operator-created Secret n8n-enterprise-secrets with the key N8N_LICENSE_ACTIVATION_KEY. All three checks live here rather than split across the variables, which would form a validation dependency cycle. kubernetes_secret.n8n exists whenever it still holds at least one of the encryption key or the license key, so setting n8n_encryption_key_secret_ref at the same time as leaving this null does not take that Secret away from the license key: chart 2.0's secretRefs.existingSecret (n8n.tf) reads only N8N_ENCRYPTION_KEY from it, independently of license.existingSecret, which this input and kubernetes_secret.n8n feed instead."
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
  description = "Existing Kubernetes Secret name and key holding a base64-encoded n8n Enterprise offline license certificate (N8N_LICENSE_CERT), for air-gapped or egress-restricted clusters that cannot reach n8n's license server to activate a key. Mutually exclusive with n8n_license_key and n8n_license_key_secret_ref. Exactly one of the three must be set, or at most one of the two references when create_kubernetes_resources = false (see n8n_license_key_secret_ref, which owns that validation). The module does not read the Secret's value; Terraform renders only the name and key into the chart's env.shared map as a secretKeyRef reference (n8n.tf), not into the chart's license.existingSecret block, which only ever maps to N8N_LICENSE_ACTIVATION_KEY. license.enabled still renders true on this path because the chart also gates N8N_MULTI_MAIN_SETUP_ENABLED on license.enabled, independent of which credential backs it. key defaults to \"cert\" when omitted."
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
  description = "N8N_ENCRYPTION_KEY value. Leave null (the default) to let the module generate one with random_id (32 bytes, rendered as 64 hex characters), matching every deployment's behavior before this input existed. THIS IS NOT A ROTATION MECHANISM. n8n's own docs describe this as the instance's master key, set once at deployment time, and state plainly that it never changes; a second, distinct key (the data encryption key, stored in the database and itself encrypted by this one) is what n8n's own key-rotation feature (N8N_ENV_FEAT_ENCRYPTION_KEY_ROTATION, a one-way operation with no rollback) actually rotates, unrelated to this input. Setting this variable to a NEW value against a database that already holds credentials encrypted under a DIFFERENT key does not migrate or re-encrypt anything: n8n reads the new key, the stored credentials were written under the old one, and every one of them becomes permanently unreadable with no n8n-side recovery path. The only supported uses of a non-null value are (1) the first deployment against a brand-new, empty database, where there is nothing yet encrypted to mismatch, and (2) restoring the EXACT ORIGINAL key into a rebuilt stack pointed at a database that already holds credentials encrypted under that same original key: a rebuilt cluster, a cross-region standby, or any fresh terraform apply reattaching to an existing RDS instance or snapshot. Retrieve that original value beforehand with `terraform output -raw n8n_encryption_key` (or wherever it was backed up per that output's own warning); never invent a new one for an existing database. Must be exactly 64 hexadecimal characters (32 bytes) to match the shape n8n and the chart expect and what random_id has always produced; a shorter or non-hex value is rejected at plan time rather than reaching n8n and failing less legibly there. Kept as a static input compared at plan time (`== null`) rather than left to a resource distinction, because gating `random_id.n8n_encryption_key`'s `count` on it is what lets Terraform decide at plan time whether to generate a key at all, and a `moved` block in refactoring.tf absorbs the resulting address change for every deployment that leaves this null, so upgrading onto this input is a no-op as long as the value is not set. Leave this null as well when n8n_encryption_key_secret_ref is set instead; setting both is rejected at plan time."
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
  description = "Existing Kubernetes Secret carrying N8N_ENCRYPTION_KEY, instead of supplying the value through n8n_encryption_key. Different in shape from the other three secret-reference inputs below: the chart's secretRefs.existingSecret (n8n.tf) names a Secret that the chart reads N8N_ENCRYPTION_KEY from by one hardcoded key name, so your Secret only needs to carry that one key -- chart 2.0 no longer reads N8N_HOST, N8N_PORT or N8N_PROTOCOL from it at all (n8n-io/n8n-hosting decisions/0012-env-as-per-component-maps.md); those three are set elsewhere now (N8N_PORT from the chart's own service.port, and the module's editor.url/webhook.url values cover what N8N_HOST and N8N_PROTOCOL used to), and your existing Secret needs no change if it still carries them, since the chart simply stops reading those keys. key defaults to \"N8N_ENCRYPTION_KEY\" and exists only for shape parity with the other three secret-reference inputs: the chart hardcodes the key name it reads on this path, so this module rejects any other value at plan time rather than silently ignoring it. Setting this input gates kubernetes_secret.n8n's encryption-key data to nothing, but that Secret still exists and still carries the license key whenever n8n_license_key_secret_ref and n8n_license_cert_secret_ref are both left null: chart 2.0's secretRefs.existingSecret and license.existingSecret are two independent values, so the two no longer have to share one Secret the way a four-key Secret once forced them to. The task runner auth token is unaffected: it lives in its own module-managed Secret, kubernetes_secret_v1.n8n_task_runner_token, which taskRunners.authToken.existingSecret points at regardless of this input. Setting this alongside n8n_encryption_key is rejected at plan time. The module does not verify that the referenced Secret exists or carries the required key: a missing key surfaces only as a pod stuck in CreateContainerConfigError, not as a Terraform error."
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
  description = "Whether n8n main pods detach their floating license entitlement on shutdown. Maps to N8N_LICENSE_DETACH_FLOATING_ON_SHUTDOWN. n8n's upstream default is true, which is safe for a single main but breaks multi-main (n8n_main_hpa_min_replicas > 1, the module default): the leader main detaches on shutdown and zeroes the shared floating cert in the database, so any fresh main pod that starts as a follower reads the zeroed cert, fails the init-time license gate, and crash-loops — which can push a Helm release with atomic on (n8n_helm_atomic = true) into a stuck pending-rollback state (see docs/troubleshooting.md and <https://github.com/n8n-io/terraform-aws-n8n/issues/49>). The module defaults this to false, overriding n8n's own default, because all mains share the same device fingerprint: a single floating seat is reused across restarts and nothing leaks. Set to true only to restore n8n's upstream behavior, and only for single-main deployments. On the single-main path (n8n_main_hpa_min_replicas = 1) this crash-loop cannot happen at all — there is no follower to race — so the default of false is harmless there too and is left in place for one uniform behavior regardless of topology."
  type        = bool
  default     = false
}

# ── EKS cluster ───────────────────────────────────────────────────────────────

variable "eks_secrets_encryption_enabled" {
  description = "When true (the default), envelope-encrypt Kubernetes Secrets and the EKS control-plane CloudWatch log group with a module-created Customer Managed KMS Key (aws_kms_key.eks). Clears Checkov findings CKV_AWS_58 and CKV_AWS_158. The supported AWS provider associates encryption with an existing unencrypted cluster in place; disabling it again is irreversible in EKS and therefore forces cluster replacement; because the node group is create-before-destroy and Terraform applies that to the cluster too, the cluster's fixed name makes that apply fail with a name conflict instead of deleting the cluster. Turning encryption off on an existing cluster is therefore not supported through this module; an unencrypted cluster means a new cluster under a different cluster_name and migrating workloads to it. Set to false before the first apply to preserve current behavior on a pre-existing cluster without secrets encryption. The CMK rotates annually and uses a 7-day deletion window (AWS minimum)."
  type        = bool
  default     = true
  nullable    = false
}

variable "eks_network_policy_enabled" {
  description = "When true, the module adopts the cluster's vpc-cni into an EKS-managed aws_eks_addon (resolve_conflicts_on_create = \"OVERWRITE\", needed because EKS bootstraps vpc-cni as a self-managed workload at cluster creation) and sets configuration_values to enable the VPC CNI's native Kubernetes NetworkPolicy enforcement (enableNetworkPolicy = \"true\"). Requires kubernetes_version 1.27 or later, enforced at plan time by this variable's validation. That is this module's minor-version floor, not a full compatibility check: AWS's current guide (https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy-configure.html) lists 1.26.7 on platform version eks.6, or 1.27.4 on eks.5, as the minimum, and the validation cannot see patch or platform versions. New EKS clusters start on the latest platform version for their Kubernetes version. It also requires a VPC CNI build with network policy support: the same guide enables it with v1.14.0-eksbuild.3 in its steps and states 1.21.0 or later for standard and admin network policies. The module leaves addon_version unpinned, like every other addon it installs (see docs/versioning.md), so EKS selects its default build for the cluster's Kubernetes version when the addon is created. This toggle only turns on the enforcement engine: it creates no Kubernetes NetworkPolicy objects, write your own once enabled, the same split terraform-azurerm-n8n's aks_network_policy documents. Enforcement applies to every NetworkPolicy in the cluster, not only to n8n's namespace. Adopting an unmanaged vpc-cni with OVERWRITE replaces its configuration with the addon's own defaults plus this module's single enableNetworkPolicy key (on a live EKS 1.35 cluster, for example, the addon also added a CLUSTER_ENDPOINT environment variable to aws-node), discarding hand-edited aws-node DaemonSet settings (e.g. WARM_IP_TARGET, ENABLE_PREFIX_DELEGATION) that were never backed by a Terraform-managed addon. resolve_conflicts_on_update = \"OVERWRITE\" applies the same reset whenever the module later updates the addon. The module exposes no other vpc-cni settings, so while this is true vpc-cni cannot be tuned through this module; if you need other vpc-cni settings, leave this false and manage the addon yourself, as described below. Setting this back to false does not disable enforcement. It destroys aws_eks_addon.vpc_cni with preserve = true (eks.tf), so EKS stops managing vpc-cni but leaves the running DaemonSet and its configuration in place as a self-managed installation, enforcement included, which keeps pod networking up on existing and new nodes. To turn enforcement off, follow AWS's procedure (https://docs.aws.amazon.com/eks/latest/userguide/network-policy-disable.html): delete every NetworkPolicy first, then set --enable-network-policy=false on the aws-network-policy-agent container. The default, false, leaves EKS's own self-managed vpc-cni untouched on a cluster where this was never true, with zero plan diff for every existing caller. Ignored when create_eks = false (check.existing_eks_cluster_needs_its_own_network_policy_toggle warns): the module manages no vpc-cni addon on an existing cluster, and the kubernetes_version validation is skipped on that path. Also incompatible with any root module that already manages its own aws_eks_addon for the same cluster's vpc-cni, such as examples/large's WARM_ENI_TARGET/WARM_IP_TARGET tuning: AWS rejects a second Terraform resource claiming the same addon with a ResourceInUseException. If you already manage vpc-cni yourself, leave this false and fold enableNetworkPolicy = \"true\" into your own configuration_values instead."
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
  description = "Whether the EKS API server endpoint is also reachable from inside the VPC. Defaults to false, matching the module's existing behavior. When false, in-VPC traffic (worker nodes' kubelet connections included) reaches the control plane over the public endpoint via NAT; when true, the endpoint resolves to private IPs inside the VPC and that traffic stays in the VPC. Set to true to keep kubectl working from inside the VPC/VPN while restricting or disabling public access. At least one of cluster_endpoint_public_access or cluster_endpoint_private_access must be true."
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
  description = "When true (the default), the module creates the Kubernetes namespace named by var.namespace. Set to false to deploy into a namespace that already exists, e.g. one a platform team created with its own resource quotas, labels, or network policies. The module does not validate that the namespace exists; the apply fails on the first resource that references it if it does not. Kept as a static boolean rather than checking for the namespace's existence because count expressions cannot depend on values computed at apply time."
  type        = bool
  default     = true
  nullable    = false
}

variable "create_kubernetes_resources" {
  description = "When true (the default), the module creates everything it always has inside the cluster. Set to false for infrastructure-only mode: the module then makes no call to the Kubernetes API and creates no kubernetes_* or helm_* resource, Helm releases included, so a cluster operator installs the controllers and n8n with tooling of their own (Helm, Argo CD, Flux). Skipped in that mode: the n8n Helm release, the namespace, every Secret, the ServiceAccount, the webhook HorizontalPodAutoscaler, both PodDisruptionBudgets, the Ingress with its Route 53 alias records, the redis_exporter, the gp3 StorageClass, and the Load Balancer Controller, Cluster Autoscaler, metrics-server and KEDA releases. It overrides install_lbc, install_cluster_autoscaler, install_metrics_server, install_keda, create_namespace, create_ingress, n8n_webhook_hpa_enabled, n8n_webhook_pdb_enabled, n8n_worker_pdb_enabled, lbc_pdb_enabled, redis_exporter_enabled and the StorageClass half of create_ebs_csi without a warning, whatever they are set to. Apart from the Route 53 alias records, which point at the load balancer of the Ingress the module no longer creates, the AWS side is not affected, and each AWS resource keeps following the input that already controls it: the EKS cluster, node group and EKS add-ons (create_eks; create_ebs_csi for the EBS CSI driver), RDS (create_database), ElastiCache (create_elasticache), S3 (create_s3_bucket), the ACM certificate (route53_zone_id), and the IAM roles and Pod Identity associations, including the ones the operator's controllers and n8n use. On an existing cluster (create_eks = false) the controller IAM still follows install_lbc and install_cluster_autoscaler. The n8n_helm_values output carries the chart values the operator installs with, as release n8n in var.namespace; the inputs that configure n8n itself keep shaping them. The operator owns the application secrets: the module generates no encryption key or task runner token, and n8n_license_key and n8n_encryption_key must be null. So must db_password on an external database (create_database = false) and redis_auth_token on an external Redis (create_elasticache = false); use db_password_secret_ref and redis_auth_token_secret_ref there. On the module-managed database and Redis both inputs stay ignored, as in every mode. The kubernetes, helm and time providers are still downloaded by terraform init. For new deployments only: setting this to false on a running deployment makes Terraform uninstall n8n and the controllers and delete the Secrets and the namespace it created, with everything in that namespace, including Secrets named through a *_secret_ref input, and it does not hand anything over. Back up the n8n encryption key outside the cluster first. See docs/infrastructure-only.md for the Secrets, ServiceAccounts and other objects the operator creates, and for the teardown order."
  type        = bool
  default     = true
  nullable    = false
}

# ── Ingress ───────────────────────────────────────────────────────────────────

variable "create_ingress" {
  description = "When true (the default), the module creates the ALB Ingress that fronts n8n: a single internet-facing ALB routing /webhook to the webhook processors and / to the mains. Set to false to supply your own, customer-managed Ingress resources instead, for example the two-ALB split where an internet-facing ALB serves /webhook and a separate internal (VPN-only) ALB serves the admin UI. When false the module also skips the Route 53 alias A-record and the ALB lookup behind it, since there is no module-owned ALB to point at; the ACM certificate is still issued when route53_zone_id is set. Point your own Ingresses at the module-created Services n8n_service_name and n8n_webhook_service_name, both on port 5678. Kept as a static boolean because count expressions cannot depend on values computed at apply time."
  type        = bool
  default     = true
}

variable "ingress_scheme" {
  description = "ALB scheme for the module-managed Ingress: internet-facing (the default) or internal. Use internal to keep n8n reachable only from within the VPC and any peered/VPN networks. Ignored when create_ingress = false. An internal scheme makes the Route 53 alias record resolve to private addresses, which is the intended behavior for a private deployment. An ALB's scheme is immutable once created; changing this on an existing deployment makes the AWS Load Balancer Controller delete and recreate the ALB, which drops the DNS target until the new one is provisioned. See docs/build-time-decisions.md."
  type        = string
  default     = "internet-facing"

  validation {
    condition     = contains(["internet-facing", "internal"], var.ingress_scheme)
    error_message = "ingress_scheme must be either \"internet-facing\" or \"internal\"."
  }
}

variable "alb_inbound_cidrs" {
  description = "IPv4 CIDR blocks allowed to reach the module-managed ALB, rendered into alb.ingress.kubernetes.io/inbound-cidrs. Empty (the default) omits the annotation, leaving the AWS Load Balancer Controller default of 0.0.0.0/0, so the ALB accepts connections from anywhere. IMPORTANT: the module-managed ALB serves the webhook path prefixes as well as the editor UI, and this restriction applies to the whole load balancer rather than per path, so it blocks inbound production webhooks from third-party senders (Slack, Stripe, GitHub, Telegram) as surely as it blocks a browser. Use it when nothing external needs to call in, or when every sender is on a known range. To lock down the editor while keeping webhooks public, run two load balancers instead: see examples/split-ingress. This narrows an internet-facing ALB; it is not the same as ingress_scheme = \"internal\", which moves the ALB into private subnets and off public DNS. The restriction applies to every listen port, so port 80 (the HTTPS redirect) is filtered too. IPv4 only, matching the ALB this module builds: it leaves the controller's default ipv4 address type in place, so an IPv6 rule would never match a client. A dualstack ALB needs a VPC and subnets with IPv6 CIDRs, which the module does not create; set the whole allow-list on the annotation through ingress_annotations if you run one. LBC ignores this annotation when alb.ingress.kubernetes.io/security-groups is set through ingress_annotations, because the caller then owns the security group. An IngressClassParams setting spec.inboundCIDRs does replace this annotation rather than merging with it, but only for an Ingress the controller classifies through spec.ingressClassName; the module-managed Ingress also carries the legacy kubernetes.io/ingress.class annotation, which the controller matches first, so a populated IngressClassParams cannot override this input. See docs/troubleshooting.md, which has the kubectl commands and covers the caller-owned Ingresses that are exposed. LBC also reverts hand-edits to the security group it manages, so widening the range back after locking yourself out is a terraform apply, not a console fix. Ignored when create_ingress = false."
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
  description = "VPC managed prefix list IDs allowed to reach the module-managed ALB, rendered into alb.ingress.kubernetes.io/security-group-prefix-lists. Empty (the default) omits the annotation. Carries the same blast radius as alb_inbound_cidrs: the restriction covers the whole ALB, webhook paths included, so third-party webhook senders outside the lists stop reaching n8n. Preferred over alb_inbound_cidrs when the allowed ranges are already maintained as a prefix list, or shared across load balancers and security groups: the list is edited in one place and every reference follows, instead of re-applying this module for a range change. Combines with alb_inbound_cidrs, which is a union rather than an intersection. Mind the security group quota: a rule referencing a prefix list counts against the rules-per-security-group quota (default 60, quota code L-0EA8095F) by the list's max-entries weight rather than as one rule, once per listen port, and this ALB listens on 80 and 443, so everything counts twice. Keep 2 x (combined list weight + number of alb_inbound_cidrs entries) at or under the quota. A list too heavy to fit, and most AWS-managed lists are (the CloudFront origin-facing list weighs 55, needing 110 rules of the default 60 by itself), takes the ALB offline for every source instead of failing the apply: the controller revokes the existing rules first, then RulesPerSecurityGroupLimitExceeded stops it from authorizing the new ones, and the security group is left with no ingress rules at all, webhooks included, while terraform apply reports success. Verified live against LBC v3.5.0. Recovery is shrinking the lists (or raising the quota) and re-applying; see docs/troubleshooting.md. LBC ignores this annotation when alb.ingress.kubernetes.io/security-groups is set through ingress_annotations. An IngressClassParams setting spec.prefixListsIDs replaces this annotation rather than merging with it, but cannot reach the module-managed Ingress, for the reason given on alb_inbound_cidrs; see docs/troubleshooting.md. Ignored when create_ingress = false."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for id in var.alb_inbound_prefix_list_ids : can(regex("^pl-([0-9a-f]{8}|[0-9a-f]{17})$", id))])
    error_message = "Each entry in alb_inbound_prefix_list_ids must be a managed prefix list ID of the form pl-xxxxxxxx (8 or 17 lowercase hex characters, the two lengths AWS issues), not a prefix list name or ARN."
  }
}

variable "ingress_annotations" {
  description = "Extra annotations for the module-managed Ingress, merged over the module's defaults (last write wins). Use this for AWS Load Balancer Controller features the module has no opinion on: alb.ingress.kubernetes.io/wafv2-acl-arn, subnets, security-groups, load-balancer-name, group.name, access log settings. Overriding alb.ingress.kubernetes.io/target-group-attributes drops the session stickiness that keeps WebSocket connections pinned to one main pod; re-include stickiness.enabled=true if you set it. Prefer ingress_scheme over setting alb.ingress.kubernetes.io/scheme here, alb_ssl_policy over setting alb.ingress.kubernetes.io/ssl-policy here, and alb_inbound_cidrs / alb_inbound_prefix_list_ids over setting alb.ingress.kubernetes.io/inbound-cidrs or security-group-prefix-lists here, because setting both raises a plan-time warning. Ignored when create_ingress = false. Also the fix for a real subnet auto-discovery gap when two deployments of this module share one VPC (e.g. redis_host / db_host / existing_s3_bucket_name pointed at another deployment's real infrastructure, per docs/customer-managed-infrastructure.md): the Load Balancer Controller's own auto-discovery treats a subnet already tagged kubernetes.io/cluster/<other-name>=shared as ineligible for THIS cluster, not shareable, even though the same subnet still carries the kubernetes.io/role/elb / role/internal-elb tags LBC's docs describe as sufficient -- confirmed live (\"couldn't auto-discover subnets: ... N are tagged for other clusters\"). Set alb.ingress.kubernetes.io/subnets = \"<id>,<id>\" here to bypass auto-discovery entirely rather than re-tagging the other deployment's already-running subnets."
  type        = map(string)
  default     = {}
}

variable "alb_ssl_policy" {
  description = "TLS negotiation policy for the ALB HTTPS listener, wired to alb.ingress.kubernetes.io/ssl-policy. Defaults to a current, modern policy (ELBSecurityPolicy-TLS13-1-2-2021-06) so the negotiated policy is explicit and pinned in Terraform rather than left to whatever the ALB defaults to, which AWS can change without notice. Set this to any AWS-published ELB security policy name (e.g. one of the `ELBSecurityPolicy-TLS13-1-2-*` or `ELBSecurityPolicy-FS-1-2-*` families) to match a compliance baseline such as TLS 1.2 minimum or TLS 1.3-only. Ignored when create_ingress = false, or when ingress_annotations sets alb.ingress.kubernetes.io/ssl-policy directly (last write wins; the module warns when that happens)."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"

  validation {
    condition     = can(regex("^ELBSecurityPolicy-", var.alb_ssl_policy))
    error_message = "alb_ssl_policy must be an AWS-published ELB security policy name, beginning with \"ELBSecurityPolicy-\" (e.g. ELBSecurityPolicy-TLS13-1-2-2021-06)."
  }
}

variable "n8n_proxy_hops" {
  description = "Number of trusted reverse-proxy hops in front of n8n, rendered as N8N_PROXY_HOPS on every n8n pod (main, worker, webhook processor) via env.shared. n8n passes it to Express's trust proxy setting, which uses it to pick the client IP out of X-Forwarded-For; any value of 1 or more also makes n8n honor X-Forwarded-Proto. Count every proxy on the client's path that adds an X-Forwarded-For entry (HTTP proxies such as CloudFront, an ALB or an Istio gateway do; a TCP passthrough NLB does not), whatever create_ingress is set to: an ALB alone (the module's own Ingress, or a caller-owned one) is 1, so the default fits it; CloudFront in front of the ALB, or an ALB in front of an Istio ingress gateway, is 2. Too low a value attributes every request to the nearest extra proxy's IP. A value above 1 is only safe when the inner proxy accepts traffic from the outer one alone (e.g. an ALB restricted to CloudFront, see alb_inbound_prefix_list_ids): otherwise a client that reaches the inner proxy directly can forge its IP through X-Forwarded-For. At any value of 1 or more, the same holds for anything that bypasses the declared proxy chain, such as an in-cluster caller reaching the n8n Services directly. Set 0 only when nothing proxies traffic to n8n. Reserved in n8n_managed_env_names, so n8n_extra_env, n8n_worker_extra_env and n8n_worker_pools[*].extra_env cannot set it."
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
    Root EBS volume size in GiB for the EKS worker nodes. Leave null for the EKS
    managed-node-group default, which is 20 GiB. Previously unsettable: the node
    group set no disk_size at all and the module exposed no input, so every
    deployment silently took the 20 GiB default regardless of pod density.

    20 GiB is not much once the node's own baseline is accounted for. Measured on
    a 42-node m7i.4xlarge cluster running n8n at load, about 7.7 GiB per node is
    consumed before any workload growth, of which roughly 2.3 GiB is OS files
    under /usr and 3.5 to 3.8 GiB is container images and layers under
    /var/lib/containerd. The kubelet begins evicting pods at around 2.1 GiB
    available. That leaves roughly 11 GiB of usable headroom on a 20 GiB volume,
    which is a good deal less than the volume size suggests.

    Size it for TRANSIENT SPIKES, not for steady-state growth. The same cluster
    was observed sitting flat for an hour and then consuming 13 to 14 GiB per node
    within about four minutes, across 40 of 42 nodes simultaneously, before
    releasing it again just as quickly. A volume sized to the steady state has no
    margin for that and the kubelet evicts, which on this workload took out 279
    pods in one episode.

    NOTE: changing this on an existing cluster replaces every node in the group.
    With node_launch_template_enabled = true (the default), the new size bumps
    the launch template's version and EKS rolls it out as a managed update:
    it surges replacement nodes, then drains at most one old node at a time
    (update_config), which needs spare EC2 quota and subnet IPs. With it set
    to false, the change forces replacement of aws_eks_node_group.n8n, which
    is create-before-destroy: the new group becomes active before the old
    group is deleted, so the account needs capacity for both groups for a
    while, and pods on the old nodes are evicted and rescheduled (see the
    comment above aws_eks_node_group.n8n in eks.tf). Either way, plan for the rollout, and
    do not change it during a measurement run.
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
  description = "EC2 instance type for EKS worker nodes. t3.xlarge (4 vCPU, 16GB) is the recommended minimum for multi-main: the 6 n8n pods (main × 2, worker × 2, webhook × 2) request ~3,600m CPU at minimum replicas, leaving t3.medium nodes with insufficient headroom for HPA to scale. Changing this on an existing deployment replaces the node group, create-before-destroy: the new group becomes active before the old group is deleted, so the account needs EC2 quota and subnet IPs for both groups for a while. Pods on the old nodes are evicted and rescheduled, and EKS does not guarantee it waits for PodDisruptionBudgets, so single-replica pods and running executions can be interrupted. See docs/build-time-decisions.md."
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
    When true (the default), aws_eks_node_group.n8n attaches an
    aws_launch_template so the worker EC2 instances, their root EBS volumes,
    and their primary network interfaces carry local.common_tags, including
    aws-apn-id for AWS Partner Revenue Measurement. EKS does not copy the node
    group's own tags to the resources it launches, so an explicit launch
    template is the only way to get them tagged (#198).

    Attaching the launch template sets the node group's launch_template.id,
    which the AWS provider's aws_eks_node_group schema marks ForceNew: the
    first apply with this set to true on an existing node group replaces the
    entire node group. The replacement is create-before-destroy: the new
    group becomes active before the old group is deleted, so the account
    needs EC2 quota and subnet IPs for both groups for a while. Pods on the
    old nodes are evicted and rescheduled, and EKS does not guarantee it waits
    for PodDisruptionBudgets, so single-replica pods and running executions
    can be interrupted. After that, a change to the launch
    template's contents only bumps its version, which is NOT ForceNew: EKS
    rolls that out via UpdateNodegroupVersion, honoring update_config, instead
    of a Terraform replacement. That rollout surges replacement nodes before
    it drains at most one old node at a time, so each one needs spare EC2
    quota and free subnet IPs. Upgrading to the module version that added this
    input replaces the node group anyway, because the node group's name also
    changed (node_group_name_prefix), so leaving this true attaches the
    template in that same replacement. Setting it to false only defers the
    template, and turning it on later is a second replacement.

    Setting this back to false once the template is attached does not reliably
    detach it: the provider can plan that as an in-place update. Plan that
    change together with
    -replace='<module address>.aws_eks_node_group.n8n[0]', review the saved
    plan, and apply it. That is again a
    create-before-destroy node group replacement. See README.md → "AWS Partner Revenue
    Measurement tag".

    node_disk_size reaches the launch template's block_device_mappings instead
    of the node group's own disk_size when this is true, because the EKS API
    rejects disk_size outright once a launch template is attached; the
    resulting volume size is unaffected by this toggle either way. The launch
    template also sets the root volume's encrypted = true, using the region's
    default EBS key. If that default is a customer managed KMS key, its key
    policy must allow the Auto Scaling service-linked role to use the key and
    create grants, or the new nodes fail to launch. With this set to false,
    root volumes are encrypted only if EBS encryption by default is on in the
    region.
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
  description = "When true (the default), the module installs the AWS Load Balancer Controller via Helm. Set to false only when an identical install already exists in the cluster, e.g. one a platform team manages through GitOps. The IAM role, policy and Pod Identity association this module creates for the aws-load-balancer-controller ServiceAccount in kube-system are all created whenever this is true OR create_eks is true, and all skipped when both are false, so this toggle never strands an IAM role nothing can assume. On create_eks = true (a freshly created cluster), nothing can already be bound to that ServiceAccount, so the association is created regardless of this toggle, which is what lets an externally-installed LBC on the new cluster still get its IAM binding. On create_eks = false (an existing cluster), that assumption doesn't hold: the ServiceAccount may already carry an association, e.g. one from a previous invocation of this exact module against the same cluster, and EKS hard-rejects a second association for a ServiceAccount that already has one. Setting this to false on that path is read as an attestation that an association already exists there. Must stay true whenever create_ingress = true: kubernetes_ingress_v1.n8n waits for LBC to provision an ALB (wait_for_load_balancer = true) and that wait times out the apply if no controller is running to service it. Disabling this while an external LBC is not yet Ready can also race helm_release.keda; see the ordering note in modules/controllers/keda.tf."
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
  description = "When true (the default), the AWS Load Balancer Controller chart renders a PodDisruptionBudget with maxUnavailable = 1, so a node drain (node group replacement, Cluster Autoscaler scale-down, kubectl drain) evicts at most one of its two replicas at a time. Without it both replicas can be stopped in the same second, which drops ALB target registration and can cause a brief 502 during the switch. Set to false if your own policy (e.g. a PodDisruptionBudget managed outside Terraform) already covers the controller, or if you need drains to ignore it. The budget is a voluntary-disruption guard only: EKS can still terminate nodes after a node group deletion timeout without honoring it. Ignored when install_lbc = false."
  type        = bool
  default     = true
  nullable    = false
}

variable "install_cluster_autoscaler" {
  description = "When true (the default), the module installs the Kubernetes Cluster Autoscaler via Helm. Set to false only when an identical install already exists in the cluster, e.g. one a platform team manages through GitOps, or when node_desired = node_max and the node group is meant to stay a fixed size. The IAM role, policy and Pod Identity association for the cluster-autoscaler ServiceAccount all follow the same create_eks-aware rule as install_lbc's (see that variable's description): created when this is true or create_eks is true, skipped only when both are false, since an existing cluster may already carry this ServiceAccount's association from elsewhere and a second one would collide with it. With no autoscaler running at all, node_max is not enforced automatically: nodes stay at whatever desired_size last converged to, and the autoscaling capacity check in scaling.tf still assumes an autoscaler will eventually add nodes up to node_max, so a caller relying on this toggle to go without one entirely should also lower the HPA/KEDA maxima to what the fixed node count can actually schedule."
  type        = bool
  default     = true
}

variable "install_metrics_server" {
  description = "When true (the default), the module installs metrics-server via Helm. EKS does not ship it by default, and without it every CPU-based HPA target reads \"cpu: <unknown>\" and never scales. Set to false only when an identical install already exists in the cluster, e.g. one a platform team manages through GitOps, or the caller's own metrics pipeline already serves the metrics.k8s.io API. kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook (scaling.tf) is a CPU-resource HPA and depends on metrics-server existing somewhere; disabling this with no equivalent running leaves that HPA permanently unable to read CPU and stuck at its minimum replica count. That failure is silent: it does not fail the apply, only the autoscaling."
  type        = bool
  default     = true
}

variable "install_keda" {
  description = "When true (the default), the module installs the KEDA operator via Helm into the keda namespace. Set to false only when an identical install already exists in the cluster, e.g. one a platform team manages through GitOps. The n8n Helm release always sets keda.enabled = true in its values (n8n.tf), which makes the chart emit a ScaledObject for the worker deployment regardless of this variable; if no KEDA operator and CRDs are registered anywhere in the cluster when that manifest applies, helm_release.n8n fails outright with an unrecognized-kind error, not a silent misbehavior like install_metrics_server's failure mode. Disabling this while an external KEDA is not yet Ready can also race helm_release.lbc; see the ordering note in modules/controllers/keda.tf. Flipping this from true to false on an already-applied stack (rather than a full terraform destroy) can hang the apply indefinitely: nothing in this toggle touches helm_release.n8n, so its live ScaledObject is never removed, and Helm's own uninstall of the KEDA chart deletes the operator before the scaledobjects.keda.sh CRD, whose deletion then blocks forever on that still-live instance's finalizer with no operator left running to clear it. Delete the n8n-rendered ScaledObject(s) by hand before disabling this on a live cluster, or expect to break the deadlock manually (patch the ScaledObject's finalizers to empty)."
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
# Bumping a default here is a module change worth its own CHANGELOG entry,
# because it upgrades a cluster-scoped controller for every consumer who has
# not pinned. See AGENTS.md → "When adding a new input".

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
  description = "KEDA Helm chart version. Defaults to 2.21.0, which KEDA's compatibility matrix tests on Kubernetes 1.34 through 1.36. The chart does not block other versions, so on a cluster outside that window pin a release the matrix covers (\"2.20.2\" on 1.33, \"2.19.0\" on 1.32, \"2.18.3\" on 1.31) as a temporary hold, reviewing it for security: those releases do not carry the CVE-2026-77524 fix in 2.21.0. KEDA ships its CRDs in this chart, and the n8n chart always emits a ScaledObject (n8n.tf sets keda.enabled = true unconditionally), so a downgrade far enough to drop the ScaledObject API version the n8n chart renders fails helm_release.n8n outright rather than degrading. Ignored when install_keda = false."
  type        = string
  default     = "2.21.0"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.keda_chart_version))
    error_message = "keda_chart_version must be an exact SemVer 2 version such as \"2.21.0\". Helm resolves chart versions literally here, so a range (\">= 2.21\", \"~2.21.0\"), a leading \"v\", or a floating tag is not accepted."
  }
}

variable "n8n_image_tag" {
  description = "n8n application image tag to deploy (e.g. \"3.4.1\"). When it is null (the default), the selected Helm chart's own default applies: chart 2.0.0 uses its appVersion, 3.4.1 (n8n 3.x), while 1.11.0 used the floating `stable` tag. Chart 2.x needs n8n 3.x, so a tag that reads as a version below 3.0 fails the plan (a precondition on helm_release.n8n): an n8n 2.x main stops at startup on chart 2.x. A chart upgrade can therefore downgrade an unpinned application. Inspect and pin the currently running n8n version before upgrading the chart; see docs/upgrading-n8n.md. Keep a concrete tag for reproducible, incremental upgrades. See <https://docs.n8n.io/2-0-breaking-changes/> for the n8n 2.x migration guide."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_image_tag))
    error_message = "n8n_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"1.2.3\", \"1.2.3-alpine\"). Set to null to use the selected chart's default."
  }
}

variable "n8n_image_repository" {
  description = "Container image repository for the n8n application, without a tag (e.g. \"123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n\"). When it is null (the default), the Helm chart's own repository applies (currently `docker.n8n.io/n8nio/n8n`). Point this at a custom image built from the n8n base image to bake community packages into the image itself, which removes the boot-time npm install that n8n_reinstall_missing_packages performs on every pod start. Set the tag through n8n_image_tag, not here. Two things come with a custom image: the image has to be pullable, which a public registry or an ECR repository in this account already is, while any other private registry needs its credentials listed in n8n_image_pull_secrets (cross-account ECR is the exception, and is better served by naming the node_group_role_arn output in the source repository's policy); and when the tag is not a published n8n version, also set n8n_task_runner_image_tag, because the chart derives the task runner sidecar's tag from this image's tag."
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
  description = "Names of existing Kubernetes secrets of type kubernetes.io/dockerconfigjson, in var.namespace, that the n8n pods authenticate to their image registry with. Leave empty (the default) for a public registry or an ECR repository in this account, which the node group's IAM role already pulls without credentials. Setting this changes who owns the ServiceAccount: the module does not use the chart's top-level imagePullSecrets value; it creates the account itself, attaches these secrets to it, and passes serviceAccount.create = false, an arrangement the chart documents and supports. The module's account takes a different name from the chart's, so that turning this on for a deployment that already exists does not collide with the account Helm still owns; the S3 Pod Identity association follows whichever name is in play, so it keeps working either way. Creating and rotating the secrets stays the caller's job, because a dockerconfigjson generated here would sit in plaintext in Terraform state; kubectl create secret docker-registry, or an operator like External Secrets, are the usual routes. This is also the wrong tool for cross-account ECR, whose authorization tokens expire after 12 hours: add the node group role to the source registry's repository policy instead and leave this empty. The node_group_role_arn output is the principal to name in that policy."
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
  description = "Whether a failed n8n Helm install or upgrade rolls itself back. Sets atomic on the n8n helm_release; cleanup_on_fail is always false. Defaults to false, consistent with the n8n chart's upgrade guide, which rolls back by hand after a database restore: a failed upgrade fails the apply and leaves the release as it is, for you to inspect and then fix forward or roll back by hand (see docs/upgrading-n8n.md#rolling-back). An automatic rollback restores the previous Kubernetes objects but never the database, so once a newer n8n has migrated it, rolling back can start the older n8n against a schema it cannot run on (n8n 3.0's first start is one such one-way migration). Set to true to have Helm roll back any upgrade, or uninstall any first install, that does not become ready within n8n_helm_timeout. With false, a failed first install is not saved to Terraform state on hashicorp/helm 3.3.0, so the next apply fails with \"cannot re-use a name that is still in use\"; see docs/troubleshooting.md. true is safe for a first install onto a new database (create_database = true), where there is no older n8n or data to protect. With create_database = false and an existing db_host, Helm still removes only Kubernetes objects: it does not undo anything n8n already migrated or wrote, so keep a database backup. Only the n8n release is affected: the cluster controller releases (LBC, Cluster Autoscaler, metrics-server, KEDA) stay atomic."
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
    V8 old-space heap ceiling in MB, emitted as
    NODE_OPTIONS=--max-old-space-size=<value> on every n8n container (main,
    worker, and webhook processor; the chart has no per-tier env path).
    Defaults to null: no NODE_OPTIONS is set and V8 sizes the heap itself,
    at roughly half the container memory limit up to a fixed cap of about
    2 GiB. Measured on the pinned image (Node 26): a 1Gi limit gives a
    ~536 MiB heap, 2Gi gives ~1072 MiB, 4Gi gives ~2144 MiB, and the cap
    holds from there. So container memory above about 4Gi buys memory the
    Node process can never allocate: measured during load validation,
    webhook pods died at the ~2,033 MB old-space ceiling with half of their
    4 GiB container limit unused.

    Size it against the SMALLEST of n8n_main_memory_limit,
    n8n_worker_memory_limit and n8n_webhook_memory_limit, leaving roughly
    25% of that limit for non-heap memory (buffers, stacks, binary data in
    flight). Example: limits of 4Gi across the board support a value around
    3072.

    On n8n builds affected by the webhook-tier heap leak, raising the
    ceiling DELAYS the fleet death, it does not prevent it, and GC pauses
    lengthen as heap approaches any ceiling (gc_frac was measured jumping
    0.06 to 0.40 in the sample where pods began dying). Pair it with a
    scheduled rolling restart of the webhook tier rather than treating it as
    a substitute for one.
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
  description = "Number of jobs each worker pod can process simultaneously, passed to n8n as the --concurrency flag via queueMode.workerConcurrency. Null (the default) omits the flag entirely, matching the chart's own default for queueMode.workerConcurrency (empty), so n8n falls back to its own default of 10. n8n takes a worker's concurrency from n8n_execution_concurrency_limit (executions.concurrency.productionLimit) instead of this flag, and ignores this flag entirely, whenever that limit is set to anything other than -1; chart 2.0 fails the Helm render outright if both are set at once in queue mode, which this module always runs in. See n8n_execution_concurrency_limit's validation, which enforces that the two cannot both be set."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_worker_concurrency == null ? true : var.n8n_worker_concurrency >= 1
    error_message = "Worker concurrency must be at least 1, or null to use n8n's own default (10)."
  }
}

variable "n8n_queue_worker_lock_duration" {
  description = "Milliseconds a worker holds a Bull job lock before it must renew it. Maps to the chart's redis.worker.lockDuration value (QUEUE_WORKER_LOCK_DURATION on the pods); must go through this chart value rather than env.shared/env.worker: once set, the chart renders its own entry for this key, and chart 2.0 fails the Helm render outright if env.shared or env.worker also sets it (n8n.validateEnv), instead of the silent last-entry-wins a plain Kubernetes env list once risked. n8n_extra_env rejects every QUEUE_ name at plan time for that reason, which surfaces the same failure earlier. Leave null for n8n's own default (60000ms). Lowering it to 10000ms or less additionally requires setting n8n_queue_worker_lock_renew_time explicitly below it: the chart's renewal default is 10000ms, so an unset renewal interval would otherwise outlast the lock. That pairing is validated on n8n_queue_worker_lock_renew_time, because Terraform forbids two variables' validations from referencing each other, so a violation is reported against that variable."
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
  description = "Milliseconds between a worker's renewals of its Bull job lock. Maps to the chart's redis.worker.lockRenewTime value (QUEUE_WORKER_LOCK_RENEW_TIME on the pods); like n8n_queue_worker_lock_duration it must go through the chart value rather than env.shared/env.worker, for the same reason: chart 2.0 fails the Helm render outright if either map also sets it. Leave null for n8n's own default (10000ms). This must stay comfortably below n8n_queue_worker_lock_duration: the worker renews on a timer, so a renew interval at or above the lock duration guarantees the lock expires before the next renewal ever fires, and every job then looks stalled to Bull's stalled-job check no matter how healthy the worker is. Lowering it increases Redis command volume proportionally to in-flight jobs, which is a real cost on a single-threaded Redis near saturation, so it is a diagnostic knob as much as a tuning one: if stalls get WORSE when you shorten it, the constraint is Redis throughput rather than missed timers on a busy worker event loop."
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
    Milliseconds between Bull's checks for stalled jobs. Maps to the chart's
    redis.worker.stalledInterval value (QUEUE_WORKER_STALLED_INTERVAL on the
    pods), not to env.shared or env.worker, for the same chart-render-failure
    reason as the two lock variables. Leave null for n8n's own default (30000ms).

    n8n itself documents 0 as "disable stall checking", but THAT IS NOT REACHABLE
    THROUGH THIS CHART and this variable cannot offer it. The chart's
    values.schema.json declares redis.worker.stalledInterval as
    `{"type": "integer", "minimum": 1000}`, so 0 is rejected during schema
    validation ("minimum: got 0, want 1,000") and a quoted "0" is rejected as the
    wrong type ("got string, want integer"). The minimum of 1000 is enforced by
    the validation below so the failure lands at plan time with this
    explanation, rather than as a Helm schema error at apply time that names a
    values path and not a reason.

    Disabling stall checking on this chart therefore requires a chart change, and
    it is worth raising upstream, because of what stall detection actually does in
    n8n v2, which is less than the name suggests. n8n hardcodes Bull's
    `maxStalledCount` to 0 (packages/cli/src/scaling/scaling.service.ts), so a job
    detected as stalled is failed PERMANENTLY rather than retried, and n8n's own
    queue recovery only marks such executions `crashed` without re-running them.
    Stall detection therefore never recovers work: it converts a stalled job into
    a failure sooner. Disabling it means a slow-but-alive worker finishes its job
    instead of having it killed, at the cost of a genuinely dead worker's job
    sitting in the active list until queue recovery notices.

    Note the related QUEUE_WORKER_MAX_STALLED_COUNT is deliberately NOT exposed
    here. The chart still sets it (redis.worker.maxStalledCount, default 1) but
    n8n v2 removed the environment variable and ships a breaking-change rule
    stating it is ignored, so exposing it would offer control that does not exist.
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
    Whether n8n persists execution data for SUCCESSFUL executions: "all" or "none".
    Verified against n8n source (packages/@n8n/config/src/configs/executions.config.ts:149,
    `saveDataOnSuccess: 'all' | 'none' = 'all'`): there is no "first" on 2.35.7, and
    the n8n default when the variable is unset is "all".

    THE REASON THIS EXISTS AS A VARIABLE. The chart renders
    `EXECUTIONS_DATA_SAVE_ON_SUCCESS` from this values path unconditionally. If a
    caller ALSO sets the same key through `n8n_extra_env`, the main and worker
    Deployments end up with the key listed twice in one container's env list.
    That is not merely untidy, it silently breaks updates: the merge key for a
    container `env` list is `name`, so a duplicated name makes Kubernetes'
    strategic-merge-patch ambiguous, and a later change can land on one
    occurrence while leaving the other stale. Kubernetes then honours the LAST
    entry at container start, so the stale value wins and the pod runs a
    configuration nobody selected.

    Observed on a live cluster 2026-08-24: after flipping the value to "all", the
    webhook-processor (which rendered the key once) correctly reported "all",
    while main and worker (which rendered it twice) both still reported "none"
    five minutes and three rollout checks later. The Helm release's own manifest
    said "all" in both positions; only the live Deployment objects disagreed.

    Set the value HERE. `n8n_extra_env` now rejects every EXECUTIONS_DATA_SAVE_*
    key the chart renders from config.data outright at plan time (see
    local.n8n_managed_env_names), so the failure mode above can no longer be
    reproduced through this module.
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
    Whether n8n saves execution data as each node executes, not just at the end
    of the run. Maps to the chart's `executions.data.saveOnProgress`
    (`EXECUTIONS_DATA_SAVE_ON_PROGRESS` on the pods). Verified against n8n
    source (packages/@n8n/config/src/configs/executions.config.ts:153,
    `saveExecutionProgress: boolean = false`): n8n's own default is false, and
    this variable defaults to the same, matching the literal it replaces, so no
    existing deployment's rendered values change. Enabling it adds a database
    write per node execution, which is a real cost at high throughput; it earns
    that cost when you need mid-run progress to survive a crash.

    Same duplicate-key hazard as `n8n_executions_data_save_on_success`: the
    chart renders this key unconditionally, so set it here, never through
    `n8n_extra_env`, which rejects this exact name outright at plan time (see
    local.n8n_managed_env_names).
  EOT
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_executions_data_save_manual_executions" {
  description = <<-EOT
    Whether n8n persists execution data for MANUAL executions (runs started
    from the editor). Maps to the chart's
    `executions.data.saveManualExecutions`
    (`EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS` on the pods). Verified against
    n8n source (packages/@n8n/config/src/configs/executions.config.ts:157,
    `saveDataManualExecutions: boolean = true`): n8n's own default is true, and
    this variable defaults to the same, matching the literal it replaces, so no
    existing deployment's rendered values change.

    Same duplicate-key hazard as `n8n_executions_data_save_on_success`: the
    chart renders this key unconditionally, so set it here, never through
    `n8n_extra_env`, which rejects this exact name outright at plan time (see
    local.n8n_managed_env_names).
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
  description = "Maximum concurrent production executions, set on workers as N8N_CONCURRENCY_PRODUCTION_LIMIT in the chart's env.worker map (chart 2.0.0 removed executions.concurrency.productionLimit). Emitted only when it is not -1. Defaults to -1, n8n's own default, which disables the limit and leaves worker concurrency to n8n_worker_concurrency (or n8n's own default of 10 if that is also unset). Set this to a positive number to cap concurrent production executions; n8n then takes every worker's concurrency from this value instead of n8n_worker_concurrency's flag, and n8n_worker_concurrency must be left null while this is set to anything other than -1, since chart 2.0 fails the Helm render outright when both are set in queue mode (which this module always runs in). See the validation below, which enforces that."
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
  description = "Where n8n stores the data of each new execution. Maps to N8N_EXECUTION_DATA_STORAGE_MODE. \"database\" (the default) keeps execution data in PostgreSQL, matching n8n's own default, and emits no env var. \"s3\" offloads it to the module's S3 bucket, reusing the same bucket and N8N_EXTERNAL_STORAGE_S3_* connection that binary data mode already uses, so no extra bucket, IAM policy, or credentials are needed. Execution-data writes are usually the dominant write load on the n8n database at volume, so s3 is the lever for relieving measured RDS pressure. Measure before reaching for it, though: in a matched A/B on a representative real workflow (same cluster, same load, only this variable changed), database mode OUTPERFORMED s3 mode by 37.8% to 45.2% in sustained throughput, because the per-execution S3 write path costs more than the database write it replaces long before the database itself is a bottleneck (the database sat far from saturation in every measured window). The database default stands on that measurement; switch to s3 when your own database is the measured constraint, not as a default optimization. Requires n8n >= 2.27 (pin n8n_image_tag accordingly) and an Enterprise license carrying the feat:executionDataS3 entitlement, which is a different entitlement from the feat:binaryDataS3 one the always-on binary data offload uses: n8n refuses to start in s3 mode without it. There is no backfill: existing executions stay readable where they were written, and only new executions go to S3, under workflows/{workflowId}/executions/{executionId}/execution_data/bundle.json. n8n prunes those objects itself as part of the executions hard-delete path (see n8n_pruning_max_age / n8n_pruning_max_count), so do NOT add an S3 lifecycle rule that can reach execution_data/ objects (see the S3 lifecycle section in the README). Note the durability trade-off: RDS gets automated backups and point-in-time recovery (db_backup_retention_period, default 7 days) while the bucket has no versioning and no backups, and s3_force_destroy defaults to true, so in s3 mode a terraform destroy takes execution history with it unless you flip that default. See the durability section in the README. \"filesystem\" is deliberately not accepted: pod filesystems are ephemeral and unshared in this module's queue-mode topology, so execution data written there would be lost on reschedule and invisible to the other pods. See <https://docs.n8n.io/deploy/host-n8n/configure-n8n/scaling/use-external-storage>."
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
    Seconds n8n gives in-flight executions to finish after it receives
    SIGTERM, before it exits on its own. Maps to the chart's
    redis.worker.timeout value (N8N_GRACEFUL_SHUTDOWN_TIMEOUT on every n8n
    container). Leave null to keep the chart's own default of 30 seconds; the
    module then sends no override.

    Set it here, not through n8n_extra_env, n8n_worker_extra_env or a worker
    pool's extra_env, which all reject this name at plan time. The chart
    always renders its own entry for this key, and chart 2.0 fails the Helm
    render outright if env.shared or env.worker also sets it, rather than
    silently replacing it.

    n8n_termination_grace_period is a hard ceiling. Kubernetes starts that
    countdown when termination begins: the preStop hook
    (n8n_prestop_sleep) runs inside it, and SIGTERM follows the hook. So this
    value plus n8n_prestop_sleep must stay strictly below
    n8n_termination_grace_period, or SIGKILL cuts n8n's shutdown short. An
    explicit value that breaks this rule fails validation. When this input is
    null, the same rule applied to the chart's default only raises a warning
    (the graceful_shutdown_fits_grace_period check), so existing
    configurations keep planning. That warning is skipped for a custom
    n8n_chart_repository, whose default the module cannot verify.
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
  description = "When true (the default), the module creates a PodDisruptionBudget with maxUnavailable = 1 for the webhook processor Deployment, so a node drain (node group replacement, Cluster Autoscaler scale-down, kubectl drain) evicts at most one webhook processor at a time. The n8n chart (1.16.0, the default) renders a budget for the main pods only, and only in multi-main (n8n_main_hpa_min_replicas of 2 or more), so without this every webhook processor can be stopped in the same second. maxUnavailable rather than minAvailable, so a one-replica Deployment never blocks a drain: with n8n_webhook_hpa_min_replicas = 1 the budget permits evicting the only replica and protects nothing. Set to false to manage your own budget. Voluntary-disruption guard only: EKS can still terminate the nodes of a deleted node group after its timeout without honoring it."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_worker_pdb_enabled" {
  description = "When true (the default), the module creates a PodDisruptionBudget with maxUnavailable = 1 for the default worker Deployment, so a node drain evicts at most one worker at a time. The n8n chart (1.16.0, the default) renders a budget for the main pods only, and only in multi-main (n8n_main_hpa_min_replicas of 2 or more). maxUnavailable rather than minAvailable, because minAvailable = 1 on a one-replica Deployment blocks every voluntary eviction and stalls drains: at the default n8n_worker_keda_min_replicas = 1 the budget therefore protects nothing until KEDA scales to two or more workers, and raising the floor to 2 is what makes it effective, at the cost of one more pod. Evicted workers still receive SIGTERM and get n8n_termination_grace_period to finish in-flight executions. Does not cover n8n_worker_pools Deployments. Set to false to manage your own budget. Voluntary-disruption guard only: EKS can still terminate the nodes of a deleted node group after its timeout without honoring it."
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
  description = "Image tag for the task runner sidecar (`n8nio/runners`). When it is null (the default), the chart falls back to the n8n application image's tag, which is the right behavior as long as that tag is a published n8n version. Set this to the underlying n8n version when running a custom application image whose tag is not one (e.g. n8n_image_tag = \"3.4.1-mypackages\" together with n8n_task_runner_image_tag = \"3.4.1\"); otherwise the sidecar tries to pull `n8nio/runners:3.4.1-mypackages` and every pod carrying a runner stays in ImagePullBackOff (workers only in upstream chart 2.0.0 queue mode). Reproduced on a live cluster, where kubelet reported `docker.io/n8nio/runners:<tag>: not found`; because the release waits for readiness, the apply blocks and then fails rather than completing with broken pods, and webhook processors are unaffected since they run no runner sidecar. The tag should match the n8n version in the application image, since the runner protocol is versioned with n8n. Ignored when n8n_task_runners_enabled = false."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_task_runner_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_task_runner_image_tag))
    error_message = "n8n_task_runner_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"3.4.1\"). Set to null to inherit the n8n application image's tag."
  }
}

variable "n8n_task_runner_image_repository" {
  description = "Container image repository for the task runner sidecar (`n8nio/runners`), without a tag or digest (e.g. \"123456789012.dkr.ecr.eu-west-1.amazonaws.com/n8n-runners\"). When it is null (the default), the chart's own repository applies (currently `n8nio/runners`). Set alongside n8n_image_repository when mirroring both images into the same private registry; the two are independent, so the application and runner images can live in different repositories on the same mirror. Use n8n_task_runner_image_tag for the runner tag. Private-registry pull access is granted the same way as n8n_image_repository, through n8n_image_pull_secrets on the module-managed ServiceAccount."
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
    Mount a custom task-runner launcher config (`n8n-task-runners.json`) over the
    one baked into the runner image, from a ConfigMap you create separately. Wires
    the chart's `taskRunners.customConfig`; leave null to use the image default.

    The launcher config is the ONLY way to set the runner allow-lists, most
    notably `N8N_RUNNERS_STDLIB_ALLOW` for the native Python runner. The runner
    image ships that as an empty string, which refuses every stdlib import
    including `time` and `math`, so Python Code nodes that import anything fail
    with "Import of standard library module 'x' is disallowed".

    There is no env-var route to the same result, for two independent reasons:
    the allow-list names are absent from each runner's `allowed-env` list, so the
    launcher never forwards a pod-level env var to the runner process, and the
    file's own `env-overrides` block is applied regardless and would win anyway.

    The ConfigMap replaces the whole file, not one key, so derive it from the
    running image rather than writing it from scratch, and re-derive it when the
    runner image changes:

      kubectl exec deploy/n8n-worker -c task-runner -n <namespace> -- \
        cat /etc/n8n-task-runners.json > n8n-task-runners.json
      # edit the python runner's env-overrides, then:
      kubectl create configmap n8n-task-runners-custom -n <namespace> \
        --from-file=n8n-task-runners.json

    `config_map_key` defaults to the chart's own default, `n8n-task-runners.json`.

    Editing the ConfigMap afterwards does not restart anything, and the running
    pods keep the old file until you roll them yourself. The chart mounts this
    key with `subPath`, and a subPath mount never receives later updates to its
    ConfigMap, so the file on disk does not change even after kubelet's usual
    refresh. The module cannot roll the pods for you here: it is given the
    ConfigMap's name, never its contents, so it has nothing to hash into a pod
    annotation, exactly as with `redis_auth_token_secret_ref`. Restart the
    worker deployment after every launcher-config change:

      kubectl rollout restart deploy/n8n-worker -n <namespace>

    Upstream chart 2.0.0 mounts this config only on workers in queue mode.
    With n8n 3.0, a config copied from n8n 2.x must also add
    `--no-experimental-webstorage` to the JavaScript runner's arguments.
    For older or custom charts that also place runners on mains, restart
    deploy/n8n-main too. Each n8n_worker_pools pool on a suitable preview or
    verified custom chart also mounts it; roll those by label:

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
  description = "RDS instance class (db.t3.small is roughly $25/month). Size it from target throughput: load validation measured a narrow band of 41 to 51 database transactions per completed execution across every clean workload type tested (no-op webhook, a representative 34-node real workflow, HTTP-heavy and binary-heavy variants), so required database TPS is roughly target executions/s x 45. As an upper reference point, a db.r6g.8xlarge-class Aurora writer sustained 22,512 TPS in the same validation series. The measurement is per EXECUTION, so workflows triggering sub-executions or heavy Code-node DB access sit above the band; verify against your database's measured transactions per second once live. Burstable classes (db.t3.*, db.t4g.*) also have low default connection limits that scale with instance memory. check.db_postgresdb_pool_size_fits_known_max_connections (database.tf) compares the autoscaler ceilings against the connections n8n can use on this class. That figure is measured on a live instance for db.t3.small (the default), reused for db.t4g.small, and estimated from nominal memory for the other classes in its table, where the live limit can be lower, so silence does not prove the ceilings fit; confirm the live connection budget (SHOW max_connections, reserved connections, and other clients). See docs/sandbox.md for the arithmetic and the threshold at the module defaults. Raising n8n_worker_keda_max_replicas or n8n_webhook_hpa_max_replicas past their defaults, raising n8n_main_hpa_max_replicas in multi-main mode (with n8n_main_hpa_min_replicas = 1 the check counts one main pod regardless of the maximum), or adding or raising any n8n_worker_pools max_replicas (its default is an empty list), without also raising this input (or lowering db_postgresdb_pool_size) increases that demand."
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
  description = "Create and attach a custom RDS parameter group that logs DDL and queries slower than 1 second and enforces rds.force_ssl = 1. Defaults to false to preserve upgrade compatibility: aws_db_instance.n8n ignores engine_version drift, so an existing instance may still run an older PostgreSQL major than db_engine_version, and RDS rejects a parameter group from the wrong major family. Enable this for a new deployment, or only after confirming the live instance major matches db_engine_version. Changing the attached parameter group takes effect on reboot. Ignored when create_database = false."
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
    Apply RDS instance modifications as soon as the apply runs, rather than
    deferring them to the next maintenance window. Defaults to false, matching
    the AWS default and leaving every existing deployment's behaviour
    unchanged.

    Without it, changing db_instance_class reports "Apply complete" from
    Terraform while AWS quietly queues the class change in
    PendingModifiedValues for a maintenance window that can be days out, so
    the instance keeps running on the old class. The apply output does not
    say so; the only symptom is that every following terraform plan wants to
    make the same instance_class change again, because the provider reads the
    class that is actually running, and that repeats until the window passes.
    Measured incident during load validation: a resize reported clean while
    both the database and Redis stayed on their old classes, and both had to
    be forced through the AWS CLI with --apply-immediately. Set this true for
    the apply that carries a resize and verify the live class with aws rds
    describe-db-instances (DBInstanceClass, and PendingModifiedValues empty),
    then unset it so unrelated later modifications go back to honouring the
    maintenance window. Expect the immediate path to take a while and, on a
    Multi-AZ instance, to fail over: a db.t3.small to db.t3.medium change
    measured 17 minutes end to end. Ignored when create_database = false;
    an external database (for example an Aurora cluster you manage yourself)
    needs apply_immediately set on your own aws_rds_cluster_instance
    resources, where the same silent-deferral behaviour applies.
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
  description = "When true (the default), encrypt the RDS instance's storage, Performance Insights data, and the postgresql CloudWatch log group with a KMS key: a module-created Customer Managed KMS Key (aws_kms_key.db) unless db_kms_key_arn supplies an existing one, in which case the log group also needs db_logs_kms_key_arn before it is encrypted with that key rather than with CloudWatch's AWS-managed one. Clears Checkov findings CKV_AWS_16, CKV_AWS_354, and CKV_AWS_158. Flipping this from false to true on an existing RDS instance forces a replacement, because AWS does not support enabling storage encryption in place, so the upgrade path is snapshot then restore into a new encrypted instance. Set to false in your tfvars to preserve current behavior on pre-existing unencrypted deployments. The module-created CMK rotates annually and uses a 7-day deletion window (AWS minimum). Ignored when create_database = false."
  type        = bool
  default     = true
}

variable "create_db_kms_key" {
  description = "When true (the default), the module creates and manages its own Customer Managed KMS Key for the RDS instance's storage, Performance Insights data and postgresql log group. Set to false to encrypt with a key you already own, which db_kms_key_arn must then supply. A static boolean rather than inferring the same thing from db_kms_key_arn being null, for the reason docs/customer-managed-infrastructure.md gives: the module gates aws_kms_key.db on this, a count cannot depend on a value Terraform only learns during apply, and inferring from the ARN would mean a key created in the same configuration (aws_kms_key.mine.arn) fails the plan outright. With this boolean the ARN is free to be computed. Ignored when db_storage_encrypted = false or create_database = false, where no CMK is used at all."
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
  description = "ARN of an existing KMS key to use for RDS storage encryption and Performance Insights data, instead of the module provisioning its own Customer Managed Key (aws_kms_key.db). Set this together with create_db_kms_key = false, which is the input that actually stops the module minting its own key; supplying the ARN alone changes nothing and raises the db_kms_key_arn_requires_module_managed_encrypted_database check. Set both when a central security team owns all KMS keys and Terraform modules are not permitted to create new ones. Left at its null default with create_db_kms_key = true, the module creates and manages its own CMK exactly as before, so the pair is a purely additive escape hatch with no change to current behavior. Because the module gates on the boolean and never on this value, the ARN itself may be computed, e.g. a KMS key created in the same configuration. This key is deliberately NOT used for the postgresql CloudWatch log group: CloudWatch Logs rejects a key whose policy does not grant the regional service principal (logs.<region>.amazonaws.com) kms:Encrypt, kms:Decrypt, kms:ReEncrypt*, kms:GenerateDataKey* and kms:DescribeKey, no AWS provider data source exposes a key policy, so the module cannot verify yours does, and the resulting failure lands while creating the log group before the RDS instance exists. The log group therefore falls back to CloudWatch's AWS-managed encryption, and a plan-time check says so; add that statement to your key policy and set db_logs_kms_key_arn to put the log group on your key too. RDS itself needs nothing beyond the default root statement, because it reaches the key through a grant. The module describes the key while planning, which requires kms:DescribeKey (already required of anyone creating an encrypted RDS instance, alongside kms:CreateGrant), so a key that is missing, disabled, pending deletion, asymmetric or not an encryption key fails the plan instead of the apply. The key must be in the same region this module deploys into; a key in another account is fine. Must be a KMS key ARN (arn:aws:kms:<region>:<account-id>:key/<key-id>), not an alias ARN. Ignored when db_storage_encrypted = false (nothing is encrypted with a CMK) or create_database = false (no module-managed RDS instance exists to encrypt); see the db_kms_key_arn_requires_module_managed_encrypted_database check for that footgun."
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
  description = "When true, the postgresql CloudWatch log group is encrypted with db_logs_kms_key_arn, which must then be set. Only meaningful alongside create_db_kms_key = false: on the module-managed key path the module's own CMK already carries the CloudWatch Logs statement and already encrypts the log group, so there is nothing to opt into. Defaults to false, which is what leaves the log group on CloudWatch's AWS-managed key on the bring-your-own-key path, still encrypted at rest but not with your CMK, and the db_kms_key_arn_does_not_encrypt_postgresql_logs check says so on every plan. A static boolean for the same reason as create_db_kms_key: data.aws_kms_key.db_logs_byo is gated on it, and a count cannot depend on an ARN computed during apply."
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
  description = "ARN of an existing KMS key to encrypt the postgresql CloudWatch log group with, on the bring-your-own-key path only. Setting this is your assertion that the key's policy grants logs.<region>.amazonaws.com kms:Encrypt, kms:Decrypt, kms:ReEncrypt*, kms:GenerateDataKey* and kms:DescribeKey; CloudWatch Logs rejects a key without that statement (InvalidParameterException on CreateLogGroup) and no AWS provider data source exposes a key policy, so the module cannot check on your behalf. See README.md -> \"Bring your own KMS key for RDS\" for the exact statement. Set this to the same ARN as db_kms_key_arn once that statement is in place, together with db_logs_kms_key_enabled = true, which is the input that actually opts the log group onto it; supplying the ARN alone changes nothing and raises the db_logs_kms_key_arn_requires_db_logs_kms_key_enabled check. Or point it at a different key your organization has already blessed for CloudWatch Logs. Left off (the default) while create_db_kms_key = false, the log group is encrypted with CloudWatch's AWS-managed key instead: still encrypted at rest, just not with your CMK, and the db_kms_key_arn_does_not_encrypt_postgresql_logs check states that out loud on every plan. Ignored when create_db_kms_key = true, because the module's own CMK already carries the statement and already encrypts the log group, and ignored when create_database = false or db_storage_encrypted = false for the same reasons db_kms_key_arn is. Subject to the same plan-time checks as db_kms_key_arn: same region, key usage ENCRYPT_DECRYPT, spec SYMMETRIC_DEFAULT, Enabled state, and a key ARN rather than an alias ARN."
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
  description = "Identifier (or ARN, which is required for a snapshot shared from another account) of an RDS snapshot to restore the module-managed database from, instead of creating an empty one. This is the missing half of n8n_encryption_key: that input exists so a rebuilt stack can decrypt credentials an existing database already holds, and until this input existed the only way to reach that state was to restore outside the module and point at it with create_database = false, giving up the module's management of the subnet group, security group, CMK, log group retention, Enhanced Monitoring and Performance Insights. Restore and encryption key go together: restoring a database without also supplying the original n8n_encryption_key leaves every stored credential in it permanently unreadable. Four things behave differently on this path, all verified against the RestoreDBInstanceFromDBSnapshot API and the AWS provider rather than assumed. (1) This forces a replacement. snapshot_identifier is ForceNew, so setting it on a deployment that already has a database destroys that database and restores this snapshot in its place; it is meant for a fresh stack, not as a way to reload an existing one. (2) The master password still applies: RestoreDBInstanceFromDBSnapshot takes no password parameter, but the provider issues a ModifyDBInstance immediately after the restore, so the module's generated password becomes the restored instance's master password. (3) Encryption comes from the snapshot and cannot be changed while restoring. Both db_storage_encrypted and the KMS key must therefore describe what the snapshot already is: an encrypted snapshot needs db_storage_encrypted = true and db_kms_key_arn set to that snapshot's own key, and an unencrypted one needs db_storage_encrypted = false. Get it wrong and Terraform wants to replace the instance on every apply, because both arguments are ForceNew and neither can be satisfied in place; re-encrypt by copying the snapshot to a new key first. Plan-time checks catch all three of those combinations. (4) RDS ignores the database name when restoring a PostgreSQL snapshot, so the restored instance keeps its own, while this module hardcodes n8n_enterprise and db_name is ForceNew too. A snapshot whose database is named anything else therefore produces a permanent replacement diff, and nothing can check it: no data source exposes a snapshot's database name. Use a snapshot taken from a module-managed instance. Ignored when create_database = false, where the module manages no instance to restore into."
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
  description = "Upper bound in GiB for RDS Storage Autoscaling on the managed instance. null (the default) leaves autoscaling off, so AWS never grows storage on its own. When set, AWS grows allocated_storage automatically as free space runs low, up to this ceiling, and the AWS provider hides the resulting allocated_storage drift from the next plan, so no lifecycle.ignore_changes is needed. Must be a whole number of GiB at least 10% greater than db_allocated_storage (AWS rejects anything less with 'Invalid max storage size') and at most 65536 GiB, RDS PostgreSQL's 64 TiB storage ceiling. AWS checks the 10% floor against the live allocated size, which can exceed db_allocated_storage once storage has grown. To turn autoscaling off after storage has grown, set this to null and raise db_allocated_storage to the live allocated size in the same apply: without the raise, the plan tries to shrink storage, which AWS rejects, and raising db_allocated_storage first can fail this input's 10% validation. To let storage grow further, raise this ceiling. Ignored when create_database = false."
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
  description = "Name of the final DB snapshot to create when db_skip_final_snapshot = false. Required in that case; must be null when db_skip_final_snapshot = true. Must start with a letter, contain only letters, digits and hyphens, and neither end with a hyphen nor contain two consecutive hyphens (the RDS snapshot identifier rule). Must be unique across the account and region; if a snapshot with this identifier already exists, destroy fails. Good practice is to include a deployment identifier. Takes effect from the value in Terraform state, so apply a change to it before running terraform destroy. Ignored when create_database = false."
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
  description = "Additional CIDR blocks allowed to reach the module-managed RDS instance on port 5432, appended to the VPC CIDR (which is always allowed so nodes and pods can connect). Use this for a corporate network, VPN pool, or peered VPC rather than attaching a standalone aws_security_group_rule at the root, because a root-level rule is not tracked by the module's inline ingress block and gets stripped on the next plan. Duplicates, including a repeat of the VPC CIDR, are collapsed. Ignored when create_database = false: the module creates no RDS instance to attach a security group to, so this rule would front nothing."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.db_allowed_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Each entry in db_allowed_cidr_blocks must be a valid IPv4 CIDR block (e.g. 10.20.0.0/16)."
  }
}

variable "db_allowed_security_group_ids" {
  description = "Security group IDs allowed to reach the module-managed RDS instance on port 5432, in addition to the always-allowed VPC CIDR. Preferred over db_allowed_cidr_blocks for sources inside the VPC: membership follows the instances rather than their addresses, so the rule survives subnet changes and IP reuse. Use it for a bastion, a migration runner, or an app tier that already has its own group. No rule is created when the list is empty. Ignored when create_database = false: the module creates no RDS instance to attach a security group to, so this rule would front nothing."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for id in var.db_allowed_security_group_ids : can(regex("^sg-[0-9a-f]{8,17}$", id))])
    error_message = "Each entry in db_allowed_security_group_ids must be a security group ID of the form sg-xxxxxxxx."
  }
}

variable "create_database" {
  description = "When true (the default), the module creates and manages an Amazon RDS PostgreSQL instance. Set to false to use an external database (e.g. Amazon Aurora created by the caller). db_host must then be supplied, and either db_password or db_password_secret_ref. With create_kubernetes_resources = false only db_password_secret_ref is accepted, because the module creates no Secret to put a literal password in. Kept as a static boolean rather than `db_host == null` because count expressions cannot depend on values computed at apply time."
  type        = bool
  default     = true
}

variable "db_host" {
  description = "External database host. Required when create_database = false. Ignored otherwise. Use this to pass in an Amazon Aurora cluster endpoint or any external PostgreSQL host. The database name n8n connects to on this host is not configurable -- it is hardcoded to \"n8n_enterprise\" on both the create_database = true and = false paths (n8n.tf), so pointing this at a host that already runs an n8n deployment from this module shares the exact database and tables, not merely the RDS instance. This is the supported \"migrate to a new stack, keep the same RDS instance\" pattern (stop the old writer first, then cut over) confirmed live for this PR -- it is not true concurrent multi-tenant sharing of one instance across logically separate deployments, which this module does not support today."
  type        = string
  default     = null

  validation {
    condition     = var.create_database || var.db_host != null
    error_message = "db_host is required when create_database = false."
  }
}

variable "db_password" {
  description = "Password for the external database specified by db_host. Required when create_database = false, unless db_password_secret_ref supplies it instead; see that variable, which owns the combined validation to avoid a variable-validation dependency cycle between the two. Must be null when create_kubernetes_resources = false and create_database = false: the module creates no Kubernetes Secret in that mode, so the password would sit in Terraform state and reach nothing but the db_password output; create the Secret yourself and set db_password_secret_ref instead. Ignored otherwise: the module generates a random password for its managed RDS instance, or takes db_password_wo when db_password_write_only = true."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.create_kubernetes_resources ? true : (var.create_database ? true : var.db_password == null)
    error_message = "db_password must be null when create_kubernetes_resources = false and create_database = false. The module creates no Kubernetes Secret in that mode, so the password would be stored in Terraform state and used by nothing but the db_password output. Create the Secret yourself and name it with db_password_secret_ref. See docs/infrastructure-only.md."
  }
}

variable "db_password_secret_ref" {
  description = "Existing Kubernetes Secret carrying the database password, instead of supplying the value through db_password. name is the Secret's name in var.namespace; key defaults to \"password\", matching the chart's database.passwordSecret.key default. Required on two paths: the external database path (create_database = false, as the counterpart to db_password), and the module-managed write-only path (create_database = true with db_password_write_only = true), since the module cannot copy a write-only value into a Kubernetes Secret it manages. Disallowed (must stay null) when create_database = true and db_password_write_only = false; aws_db_instance.n8n (database.tf) needs the password's actual value to provision the instance in that case, and a Kubernetes Secret name cannot supply it. Setting this alongside db_password is rejected at plan time, and so is setting neither when create_database = false. The module does not read the Secret's value on either required path."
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
    error_message = var.create_kubernetes_resources ? "db_password or db_password_secret_ref is required when create_database = false." : "db_password_secret_ref is required when create_database = false and create_kubernetes_resources = false. The module creates no Kubernetes Secret in that mode, so a literal db_password is rejected. Create the Secret yourself and name it with db_password_secret_ref. See docs/infrastructure-only.md."
  }
}

variable "db_password_write_only" {
  description = "When true, the module writes the RDS master password through aws_db_instance.n8n's write-only password_wo argument (sourced from db_password_wo) instead of generating a password with random_password.db_password and storing it in plain text in Terraform state. Requires db_password_wo to be set and db_password_secret_ref to reference a Kubernetes Secret you populate yourself (for example, synced from AWS Secrets Manager via External Secrets Operator), the module cannot copy a write-only value into kubernetes_secret.n8n_db, so it creates no managed Secret and the db_password output is null on this path. Ignored (must stay false) when create_database = false; the module never manages a password for an external database. Safe to set from the first apply of a new deployment. On an EXISTING password-managed instance, follow the migration recipe in README.md -> \"Switching to the write-only RDS password\" rather than flipping it directly, because of the open provider bug hashicorp/terraform-provider-aws#42582."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = var.db_password_write_only ? var.create_database : true
    error_message = "db_password_write_only has no effect when create_database = false; the module never manages a password for an external database."
  }
}

variable "db_password_wo" {
  description = "RDS master password, accepted as an ephemeral, write-only value so this module never persists it in plan or state files. That holds end to end only if the calling root passes an ephemeral value too, for example an ephemeral input variable or an ephemeral resource: a non-ephemeral root input variable is saved in the caller's plan file. Required when db_password_write_only = true; must stay null otherwise, because the module generates its own password in that mode. Must meet the RDS for PostgreSQL master password rules: 8 to 128 printable ASCII characters, excluding /, \", @ and space. An empty value is rejected rather than passed on, because the AWS provider silently skips an empty write-only password on update, which would turn a rotation into a no-op. Feed this from your own ephemeral source, for example an ephemeral resource backed by AWS Secrets Manager or SSM Parameter Store in the calling root, so the value never touches state on the caller's side either. Keep the Kubernetes Secret referenced by db_password_secret_ref in sync with the same value: Terraform never copies one into the other."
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
    Milliseconds n8n allows for its database health-check ping before declaring the
    connection down (`DB_PING_TIMEOUT_MS`). Leave null for n8n's own default of
    5000. Neither the chart nor `n8n_extra_env` can set this: the chart has no
    values path for it and `DB_` is a module-managed prefix, so this variable is
    the only way to reach it.

    Raise this when pods return 503s under load while the database itself is idle.
    n8n's ping acquires a connection from the SAME pool that serves request
    traffic (`pool.connect()` in `db-connection-monitor.ts`, raced against this
    timeout), so a pool saturated by ordinary load makes the ping time out even
    though the database is perfectly healthy. One timed-out ping sets
    `connectionState.connected = false`, and a global middleware in
    `abstract-server.ts` then answers every request to that pod with a 503,
    creating no execution row and writing no log line at the failure site.

    Measured on a production deployment with a pool size of 5: 16 to 54 connection
    requests pending per pod, acquire times of 2 to 14 seconds, 91 of 160
    webhook-processor pods affected, roughly two thirds of all requests failing,
    with Aurora and PgBouncer both idle throughout and `cl_waiting` at zero.

    This ping calls `pool.connect()`, so it is also subject to
    db_postgresdb_connection_timeout_ms when that timeout fires first. Raising
    only this value above the connection timeout does not extend the health
    check's acquisition deadline.

    Size the pool from measured concurrent database operations and pool-wait
    time, while keeping aggregate capacity across all replicas within PgBouncer
    and database limits. Raise this timeout when the queue cannot be removed, or
    as defence in depth: it costs a slower reaction to a genuinely dead database,
    which is a far cheaper failure than silently returning 503 for live traffic.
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
    Consecutive failed database pings before n8n destroys and recreates the
    connection pool (`DB_PING_MAX_FAILURES_BEFORE_RECOVERY`). Leave null for n8n's
    own default of 3. Unsettable through the chart or `n8n_extra_env`, see
    db_ping_timeout_ms.

    n8n waits for the interval before each attempt and schedules the next attempt
    only after the previous one finishes. At the defaults, three failures therefore
    trigger recovery after roughly 6 seconds when each ping fails immediately, but
    after roughly 21 seconds when each ping consumes the full 5-second timeout, as
    happens when pool saturation leaves `pool.connect()` queued. The response is
    destructive: n8n tears down the pool, recreates it, and suspends connection
    acquisition while it does, so every in-flight query on that pod waits. When the
    pings are failing because the pool is saturated rather than because the database
    is unreachable, that is a feedback loop: saturation causes ping failure causes
    teardown causes every query stalling causes more saturation.

    n8n's own source acknowledges this shape. The class comment in
    `db-connection-monitor.ts` notes that a failed ping can mean "a saturated pool
    rather than a lost connection, and destroying the pool would abort every
    pending acquisition", then applies that reasoning only to sqlite and performs
    the destructive recovery on Postgres regardless. Raising this widens the margin
    before that path is taken.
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
    Milliseconds pg-pool allows for establishing a PostgreSQL connection or
    waiting for the per-process pool to free a slot
    (`DB_POSTGRESDB_CONNECTION_TIMEOUT`). Leave null for n8n's own default of
    20000. Zero disables pg-pool's acquisition timeout. Neither the chart nor
    `n8n_extra_env` can set this: the chart has no values path for it and `DB_`
    is a module-managed prefix.

    This also applies to the database monitor's `pool.connect()` call. The
    monitor separately races that call against `DB_PING_TIMEOUT_MS`, so the two
    settings are configured separately but are not runtime-independent. The
    effective health-check acquisition deadline is whichever timeout fires
    first.

    Raising this is not a fix for pool saturation. Measured on a live
    deployment, acquire time climbed smoothly past 25 seconds over a two-hour
    run, so any fixed value is crossed eventually and only the timing moves.
    Size db_postgresdb_pool_size from measured concurrent database operations
    and pool-wait time, and verify that the aggregate maximum across all main,
    worker, and webhook replicas, plus every n8n_worker_pools max_replicas,
    fits the PgBouncer and database connection budgets. Each pool is one more
    autoscaler that can reach its own ceiling independently, and its pods
    open the same pool_size connections as the default workers. Exposed here because the knob governing the failure should be
    settable, including downward for fail-fast behaviour.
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
  description = "Maximum TypeORM connection pool slots per n8n process. pg-pool creates connections lazily and checks out a slot only while a database query or transaction is active, so this is not a one-to-one match for concurrent workflows or requests. Size it from measured concurrent database operations and pool-wait time. Multiply it by the maximum main, worker, and webhook replica counts plus the sum of every n8n_worker_pools max_replicas to verify that aggregate capacity fits the PgBouncer and database connection budgets. A waiter is bounded by db_postgresdb_connection_timeout_ms unless that timeout is zero. For a module-managed database with a known instance class, check.db_postgresdb_pool_size_fits_known_max_connections (database.tf) warns at plan time when this arithmetic exceeds the connections n8n can use on db_instance_class (max_connections minus the slots reserved for superusers and RDS's internal role; see database.tf). That figure is measured for db.t3.small, reused for db.t4g.small, and estimated from nominal memory for the other classes in the table, where silence does not prove the connection pools fit; confirm the live connection budget (SHOW max_connections, reserved connections, and other clients). The default of 9 is sized so the module's default autoscaler ceilings fit the measured budget of the default db_instance_class (db.t3.small); see docs/sandbox.md for the arithmetic."
  type        = number
  default     = 9

  validation {
    condition     = var.db_postgresdb_pool_size >= 1
    error_message = "db_postgresdb_pool_size must be at least 1."
  }
}

variable "db_postgresdb_ssl_enabled" {
  description = "Whether n8n connects to the database over SSL. Set to true (the default) for direct connections to RDS or Aurora. By default the connection is encrypted but the server certificate is not verified, because the RDS CA is not in Node.js's default trust store; set db_postgresdb_ssl_reject_unauthorized = true and db_postgresdb_ssl_ca_pem to verify it (see docs/postgresql-tls.md). Set to false when n8n connects to an in-cluster connection pooler (e.g. PgBouncer) that handles SSL on its upstream leg. The pod-to-pod traffic then stays inside the cluster network."
  type        = bool
  default     = true

  # null is not meaningful here: a caller writing x = null in a module block
  # would propagate null into the validation/check conditions below rather
  # than falling back to true, and Terraform rejects a null condition
  # outright ("condition value must be a boolean"). See AGENTS.md on nullable.
  nullable = false
}

variable "db_postgresdb_ssl_reject_unauthorized" {
  description = "Whether n8n validates the database server's TLS certificate against a trusted CA, instead of only encrypting the connection. Maps to DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED. Defaults to false, preserving the module's existing behavior described on db_postgresdb_ssl_enabled: a direct connection to RDS/Aurora negotiates TLS but skips certificate verification, because RDS's server certificate chains to Amazon's own RDS-specific CA (rds-ca-rsa2048-g1 and friends), which is not in Node.js's default trust store (unlike Amazon's public Amazon Trust Services roots). Set to true to verify the certificate; supply db_postgresdb_ssl_ca_pem with the RDS CA bundle unless the pod image's own trust store already carries it. Ignored when db_postgresdb_ssl_enabled = false (there is no TLS connection to verify the certificate of), which check.db_postgresdb_ssl_reject_unauthorized_requires_ssl_enabled flags. See docs/postgresql-tls.md."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing x = null in a module block
  # would propagate null into the conditional below rather than falling back
  # to false, and Terraform rejects a null condition outright ("condition
  # value must be a boolean"). See AGENTS.md on nullable.
  nullable = false
}

variable "db_postgresdb_ssl_ca_pem" {
  description = "PEM-encoded CA certificate bundle n8n trusts for the database TLS connection, covering both the module-managed RDS path and the external db_host path. When set while db_postgresdb_ssl_enabled = true, the module passes it, with surrounding whitespace trimmed, to the n8n Helm chart's database.ssl.ca value. The chart renders it into its own ConfigMap as DB_POSTGRESDB_SSL_CA for the main, worker, and webhook-processor pods, so a Helm rollback restores the previous CA and a CA change rolls the pods. Required in practice for db_postgresdb_ssl_reject_unauthorized = true against the module-managed RDS instance: AWS's RDS CA is not a publicly trusted root, so Node.js rejects the server certificate without it. Use the bundle for your region, https://truststore.pki.rds.amazonaws.com/<region>/<region>-bundle.pem, and pass it with file(); the module never fetches it itself. The trimmed bundle may be at most 131050 bytes in UTF-8 (CRLF line endings count as two bytes per line break), because the chart passes it to each container as an environment variable and Linux refuses to start a process whose single environment string exceeds 128 KiB. That rules out the combined global-bundle.pem (about 170 KB); concatenate only the regional bundles you need instead. See docs/postgresql-tls.md for the full procedure and AWS's CA rotation schedule. Not delivered when db_postgresdb_ssl_enabled = false, and delivered but unused when db_postgresdb_ssl_reject_unauthorized = false; a plan-time warning fires in both cases. Defaults to null, which omits the database.ssl chart value entirely and changes nothing for existing deployments."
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
  description = "When true, provision Redis as a two-node aws_elasticache_replication_group (one primary, one replica) with automatic_failover_enabled and multi_az_enabled, instead of the default single-node aws_elasticache_cluster. Redis backs the Bull queue that distributes executions across workers and the multi-main leader election, so the default single node is a single point of failure: a node or AZ event stalls both until ElastiCache replaces it. Both nodes use redis_node_type, so the Redis cost roughly doubles. What this buys is that the QUEUE SURVIVES the node loss, not that n8n rides the failover out: measured on a live cluster, ElastiCache promotes the replica in about 20 seconds and every main, worker and webhook pod exits and restarts during that window (n8n's RedisClientService calls process.exit once Redis has been unreachable for QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD; raising that threshold to 30s was tried and still fell short of this failover, though a larger reconnect budget can ride one out, and wiring that threshold up is the follow-up in PR #77). Recovery is automatic and takes well under a minute, and the queued executions are still there on the promoted node. Compare that with the single-node default, where a lost node means waiting for AWS to build a new one and the queue is gone with it. FLIPPING THIS ON A DEFAULT DEPLOYMENT REPLACES REDIS: the two topologies are different resource types, so no `moved` block can bridge them and Terraform destroys the cluster before creating the replication group. Every queued and in-flight execution in Redis at that moment is lost. A deployment that already has redis_transit_encryption_enabled = true is on a replication group already, so Terraform modifies that replication group in place rather than replacing it. Live testing confirmed that the provider converges this direction in stages: the first apply raises the node count through ElastiCache's IncreaseReplicaCount API and returns with automatic failover still disabled; rerun plan and apply after the group is available to enable failover. The default redis_apply_immediately = false schedules that second change for the maintenance window; set it to true for the second apply to activate failover immediately, then unset it. Drain first and see README → \"Adding high availability to an encrypted group\" for the measured sequence."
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
  description = "Eviction policy for the module-managed ElastiCache Redis, written to a module-managed aws_elasticache_parameter_group's maxmemory-policy parameter and attached to whichever topology redis_high_availability_enabled, redis_transit_encryption_enabled, or redis_kms_encryption_enabled selects. Defaults to \"noeviction\": AWS documents the maxmemory-policy default for node-based clusters as volatile-lru (https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/ParameterGroups.Engine.html), which evicts keys carrying a TTL once Redis runs out of memory, and some of n8n's Bull queue keys (job locks) carry a TTL, so queue state could be silently removed under memory pressure. With noeviction, a full Redis instead rejects every write that needs memory with an OOM error: enqueues, Bull lock renewals (n8n does not retry a stalled job), and n8n's cache, which shares this Redis in queue mode. Size Redis for the queue and the cache together and alert on memory use; see README -> \"Redis eviction policy\". maxmemory-policy is a dynamic parameter: AWS applies a change to it immediately on every node already using the parameter group, independent of redis_apply_immediately. Changing this input therefore takes effect on the next apply, not at the next maintenance window, regardless of how redis_apply_immediately is set. The first attach of the parameter group on upgrade was also observed to take effect immediately with redis_apply_immediately = false on the single-node aws_elasticache_cluster (live test, in-sync within about 40 seconds, no reboot); the replication-group topology has not been verified live, so check the cache's parameter group status after applying there. Pin this to volatile-lru to keep pre-existing eviction behavior unchanged. Avoid the allkeys-* policies: they can also evict Bull job data, which has no TTL, so they are worse for the queue than the old default. Rolling back to a module version without this input needs a manual step first; see the README."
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
  description = "Milliseconds n8n will keep trying to reach Redis before it gives up and exits the process, wired to QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD. Leave null (the default) to use the chart's 10000, which is n8n's own default and what every existing deployment already runs. Raise it when redis_high_availability_enabled = true and you would rather n8n rode a failover out than restarted: with the default, an ElastiCache promotion outlasts the budget and every main, worker and webhook pod exits and is restarted by Kubernetes. Pick the value deliberately, because the budget is coarser than it looks. n8n does not set ioredis's connectTimeout, so it stays at 10s, and a connect to a demoted primary hangs for that full 10s before failing. Each failed attempt therefore spends about 11.1s of this budget, making the effective values 11.1s, 33.2s and 66.4s for settings of 10s, 30s and 60s. 30000 was measured failing by 1.1 seconds against a 25 second outage; 60000 survived every case measured. 60000 is also confirmed against a real ElastiCache failover, where no container terminated and the endpoint stayed stale for 48 seconds, leaving about 20 seconds of headroom. That is one observed failover, so treat it as a good default rather than a guarantee. See README → \"Surviving a Redis failover without restarting\" for the measurements."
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
  description = "Whether n8n and KEDA connect to Redis over TLS. Meaning depends on create_elasticache. With create_elasticache = true (the default), this ALSO provisions a generated AUTH token on the ElastiCache the module manages: Redis sits in private subnets behind a security group that admits only VPC traffic by default (isolation by network boundary), and this input adds encryption and credential-based isolation on top of that, worth doing when queue payloads (workflow execution data) crossing the VPC in cleartext, or an unauthenticated Redis after a network-boundary breach, are risks you need closed. Independent of redis_high_availability_enabled: this buys encryption and authentication only, and leaves the cache at one node. CHANGING THIS ON AN EXISTING create_elasticache = true DEPLOYMENT REPLACES REDIS: AWS exposes the AUTH token only on aws_elasticache_replication_group, so enabling it moves a default deployment off aws_elasticache_cluster, which drops every job queued at that moment. Drain workers and pick a maintenance window. Enabling it on a deployment that is ALREADY on a replication group (redis_high_availability_enabled = true) is supported but takes three applies, not one: AWS refuses a direct plaintext-to-encrypted transition and requires the group to pass through transit_encryption_mode = preferred first, and it refuses an AUTH token until the mode is required. Setting this variable on its own therefore plans clean and then fails at apply. Drive the migration with redis_transit_encryption_mode and redis_apply_immediately instead. The full sequence was run against a live cluster with a client connection held open across every step and interrupted service at no point; see README for the three steps, their measured durations, and why the third one is not optional. Retrieve the generated token with `terraform output -raw redis_auth_token`. With create_elasticache = false, this instead declares that the external Redis at redis_host speaks TLS: the module does not verify this, so setting it against a plaintext endpoint is a connection failure, not a security hole, and leaving it false against a TLS-only endpoint fails the same way in reverse. The module does not generate a token for a Redis it does not manage; supply one via redis_auth_token if your external Redis requires AUTH. redis_transit_encryption_mode and redis_apply_immediately describe the module-managed migration lever specifically and do not apply on this path. Worker queue-depth autoscaling picks up TLS (and the AUTH token, when active) on either path via KEDA's Redis triggers."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into local.redis_tls_active and the other
  # boolean expressions in locals.tf that key off this variable, and die with
  # an opaque "Invalid value for operand". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_kms_encryption_enabled" {
  description = "When true, encrypt Redis at rest with a module-created Customer Managed KMS Key (aws_kms_key.redis). Defaults to false, which leaves the default standalone aws_elasticache_cluster unencrypted at rest: Redis OSS at-rest encryption is available only on aws_elasticache_replication_group. Existing replication-group paths selected by HA or TLS are encrypted with the ElastiCache-managed key because redis.tf sets at_rest_encryption_enabled = true there. kms_key_id is also replication-group-only, so this is one of three variables (alongside redis_high_availability_enabled and redis_transit_encryption_enabled) that independently select the replication group. Setting this true on a default deployment replaces the standalone cache with a one-node replication group and drops queued work; drain the queue and use a maintenance window. On an existing replication group, changing kms_key_id is also ForceNew. The CMK rotates annually and uses a 7-day deletion window (AWS minimum). Ignored when create_elasticache = false."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into the count expressions in redis.tf and
  # die with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_transit_encryption_mode" {
  description = "Which clients the Redis replication group accepts while transit encryption is on. \"required\" (the default) accepts TLS only, and is where a deployment should end up. \"preferred\" accepts TLS AND plaintext on the same endpoint at the same time, which is the only way AWS allows transit encryption to be turned on for a replication group that already exists: it refuses a direct disabled-to-enabled transition and demands a pass through preferred first. That makes this input the migration lever rather than a tuning knob. A caller creating Redis for the first time should leave it alone; a caller adding redis_transit_encryption_enabled to a deployment already running redis_high_availability_enabled sets it to \"preferred\" for one apply and then back to \"required\", with redis_apply_immediately = true throughout. See README → \"Adding TLS to an existing replication group\" for the full sequence, including where the pods have to roll. Only written when redis_transit_encryption_enabled = true, since it describes a property of transit encryption; ignored otherwise. Sitting on \"preferred\" indefinitely is valid as far as AWS is concerned but leaves the endpoint accepting cleartext, so it defeats the point of enabling the feature."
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
  description = "Apply ElastiCache modifications as soon as the apply runs, rather than deferring them to the next maintenance window. Applies to both Redis topologies the module can manage: the default single-node aws_elasticache_cluster and the replication group. Defaults to false, matching the AWS default and leaving every existing deployment's behaviour unchanged. Set true when changing redis_transit_encryption_mode: AWS rejects any transit-encryption modification outright without it, with `InvalidParameterValue: Transit encryption modification should be called with applied immediately option.`, so the migration cannot proceed while this is false. Also set it true for the apply that carries a redis_node_type resize, then verify the live class with aws elasticache describe-cache-clusters (CacheNodeType, and PendingModifiedValues empty) rather than trusting the apply output: without it the resize reports \"Apply complete\" while AWS queues the class change in PendingModifiedValues for the next maintenance window, and the only symptom is that every following terraform plan wants to make the same node_type change again until the window passes. The immediate path is not quick either and the duration depends on the node types involved: one forced resize measured 41 minutes, a cache.t3.medium to cache.t3.small change on a single-node cluster measured 11 minutes, so plan the window. On the single-node topology the node is replaced, which takes Redis away for roughly two minutes; measured live, n8n's mains and webhook processors went unready for that span and reconnected without a restart. Turning it on makes other modifications immediate too, which for a replication group can mean a node reboot outside the window you picked, so prefer scoping it to the applies that need it rather than leaving it on."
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
  description = "When true (the default), the module creates and manages the ElastiCache Redis that the Bull queue and multi-main leader election run on. Set to false to point n8n at a customer-managed Redis. redis_host must then be supplied, and the module creates no ElastiCache cluster, replication group, subnet group, or security group. Mirrors create_database, and is the hook the cross-region HA/DR design uses to share one replication-capable Redis between regions. Kept as a static boolean rather than `redis_host == null` because count expressions cannot depend on values computed at apply time. AUTH and TLS are both supported on this path too: see redis_auth_token, redis_auth_token_secret_ref, and redis_transit_encryption_enabled."
  type        = bool
  default     = true

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into every Redis-tier count expression and
  # die with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_host" {
  description = "Customer-managed Redis host. Required when create_elasticache = false. Ignored otherwise. Must be reachable from the EKS node subnets on redis_port; the module creates no security group on this path, so the rules that let the nodes in are the caller's to write. AUTH (redis_auth_token / redis_auth_token_secret_ref) and TLS (redis_transit_encryption_enabled) are both optional on this path, matching what the endpoint actually requires: leave both unset if it accepts unauthenticated, non-TLS connections. For a replication group the caller manages, use its primary endpoint rather than a node address, so the name follows the primary across a failover."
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
  description = "AUTH token for an external Redis supplied via redis_host (create_elasticache = false). Optional even then: leave null if that Redis accepts unauthenticated connections, or supply the token instead through redis_auth_token_secret_ref. Must be null when create_kubernetes_resources = false and create_elasticache = false: the module creates no Kubernetes Secret in that mode, so the token would sit in Terraform state without reaching n8n; create the Secret yourself and set redis_auth_token_secret_ref instead, and restart the n8n pods yourself after you rotate the token, because the module never reads that Secret. Ignored when create_elasticache = true: the module generates and manages its own token on the ElastiCache it provisions (see redis_transit_encryption_enabled), and cannot put a caller-supplied credential on infrastructure it owns and rotates on its own schedule. Wired to n8n and KEDA the same way the module-generated token is: as a Kubernetes Secret referenced by name (QUEUE_BULL_REDIS_PASSWORD), never inlined into the Helm release values or the KEDA ScaledObject manifest."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.create_kubernetes_resources ? true : (var.create_elasticache ? true : var.redis_auth_token == null)
    error_message = "redis_auth_token must be null when create_kubernetes_resources = false and create_elasticache = false. The module creates no Kubernetes Secret in that mode, so the token would be stored in Terraform state without reaching n8n. Create the Secret yourself and name it with redis_auth_token_secret_ref. The module never reads that Secret, so restart the n8n pods yourself after you rotate the token. See docs/infrastructure-only.md."
  }
}

variable "redis_auth_token_secret_ref" {
  description = "Existing Kubernetes Secret carrying the external Redis AUTH token, instead of supplying the value through redis_auth_token. name is the Secret's name in var.namespace; key defaults to \"password\", matching the chart's redis.passwordSecret.key default. External-Redis path only (create_elasticache = false): aws_elasticache_replication_group.n8n's auth_token (redis.tf:190) needs the token's actual value to provision module-managed ElastiCache, and a Kubernetes Secret name cannot supply that, so setting this while create_elasticache = true is rejected at plan time. On the external path this is optional exactly as redis_auth_token is: leave both null if that Redis accepts unauthenticated connections. Points the chart's redis.passwordSecret, and KEDA's queue-depth trigger metadata, at your Secret instead of a module-managed one. Unlike a module-generated token, the module never reads the value inside your Secret, so it cannot roll main/worker/webhook pods when that value changes the way it does for redis_pod_annotations on the module-managed path; rolling pods after you rotate the Secret's contents is your responsibility. Setting this alongside redis_auth_token is rejected at plan time. The module does not verify that the named Secret exists or carries this key."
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
  description = "ACL username for an external Redis supplied via redis_host (create_elasticache = false). Leave null (the default) and both n8n and KEDA authenticate as Redis's default user, which is what an ElastiCache AUTH token and most self-hosted setups use. Set it when the endpoint authenticates against a named Redis 6+ ACL user, in which case redis_auth_token carries that user's password. Reaches n8n as QUEUE_BULL_REDIS_USERNAME (n8n's own config marks it \"Redis 6.0 or higher required\") and reaches the KEDA worker triggers as the redis scaler's username metadata field, so queue-depth autoscaling authenticates as the same user n8n does. Ignored when create_elasticache = true, and not merely warned about: ElastiCache AUTH has no username concept, its token authenticates as the default user, and sending a username on that path would break a connection that otherwise works. A username is not treated as a secret the way redis_auth_token is: it is a plain value in the Helm release and in the ScaledObject manifest, which is also what lets KEDA read it without resolving anything. The ACL user must be able to run the commands BullMQ uses against the bull:* keyspace, and must be able to run LLEN on bull:jobs:wait and bull:jobs:active for autoscaling to work; an ACL that authenticates but cannot read those keys leaves the worker count frozen. Diagnose that from the ScaledObject's READY condition and the KEDA operator log rather than from the HPA's TARGETS column, which reads <unknown> for a KEDA-backed worker HPA whether or not the scaler is healthy."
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
  description = "Prefix for every Redis key this n8n deployment uses: both n8n's own key prefix (N8N_REDIS_KEY_PREFIX, n8n's default is \"n8n\") and the Bull queue's own key prefix (QUEUE_BULL_PREFIX, n8n's default is \"bull\"), which this module sets to the same value so a single input keeps both in sync. Leave null (the default) to keep n8n's own defaults on both -- exactly today's behavior. Set this to a value unique per deployment whenever two or more n8n deployments (from this module or otherwise) point at the SAME external Redis (create_elasticache = false with redis_host shared across deployments), which the module cannot itself detect or prevent: without distinct prefixes, n8n's scaling-mode pub/sub command channel (\"<prefix>:n8n.commands\") is not scoped per deployment, and one deployment's workflow-activation broadcast is received by every other deployment sharing that Redis, each of which looks the workflow up in its own database, fails, and publishes an error back onto the same shared channel -- confirmed live, not theoretical. Each module-managed ElastiCache instance (create_elasticache = true, the default) is already dedicated to one deployment, so this has no effect worth setting there. Also updates the KEDA worker ScaledObject's listName metadata (scaling.tf) to \"<prefix>:jobs:wait\" / \"<prefix>:jobs:active\": leaving those at the literal \"bull:jobs:*\" while Bull itself writes under a different prefix would leave KEDA reading an empty list and queue-depth autoscaling permanently frozen at zero."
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
  description = "Name of an existing S3 bucket for n8n to use. Required when create_s3_bucket = false. Ignored otherwise (the module creates its own bucket, named n8n-<cluster_name>-<account_suffix>). The module attaches its IAM policy and Pod Identity role to this bucket's ARN so the n8n service account can read and write it, but creates no public-access block and no server-side encryption configuration on it: how a bucket you own is secured is your decision, not the module's. One thing you do have to tell the module, though, is s3_kms_key_arn, if this bucket is SSE-KMS encrypted with a Customer Managed Key. The pod role needs key permissions to read and write such a bucket at all, and the module cannot see the bucket's encryption configuration to infer them."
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
  description = "When true (the default), set the S3 bucket's default encryption to SSE-KMS with a KMS key: a module-created Customer Managed KMS Key (aws_kms_key.s3) unless s3_kms_key_arn supplies an existing one, and grant the n8n pod role kms:Decrypt / kms:GenerateDataKey / kms:DescribeKey on it. Clears Checkov finding CKV_AWS_145. This selects which key encrypts objects, not whether they are encrypted: S3 encrypts every object regardless, and setting this to false leaves new objects on SSE-S3 with S3-managed keys. S3 Bucket Keys are enabled alongside it so KMS is called per bucket rather than per object. Ignored when create_s3_bucket = false: the module creates no bucket to set a default encryption configuration on, though s3_kms_key_arn still matters there for the IAM grant. The setting applies only to objects written afterwards: existing objects keep their original encryption. Do not change true to false while any retained object uses the module-created CMK. Terraform immediately schedules that key for deletion, making those objects unreadable while the key is PendingDeletion and permanently unrecoverable after the 7-day window. See README → KMS key after terraform destroy for recovery."
  type        = bool
  default     = true
  nullable    = false
}

variable "create_s3_kms_key" {
  description = "When true (the default), the module creates and manages its own Customer Managed KMS Key for the S3 bucket it creates. Set to false to encrypt that bucket with a key you already own, which s3_kms_key_arn must then supply. A static boolean rather than inferring the same thing from s3_kms_key_arn being null, for the reason docs/customer-managed-infrastructure.md gives: aws_kms_key.s3 is gated on this, and a count cannot depend on a value Terraform only learns during apply. Ignored when s3_kms_encryption_enabled = false (the bucket uses SSE-S3 and no CMK exists) or create_s3_bucket = false (there is no module-managed bucket to encrypt, though s3_kms_key_arn still matters on that path: it is what grants the n8n pod role kms:Decrypt on your bucket's key)."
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
  description = "ARN of an existing Customer Managed KMS Key to use for S3 bucket encryption, instead of the module provisioning its own CMK (aws_kms_key.s3). Does two things, and which of them apply depends on create_s3_bucket and s3_kms_encryption_enabled. When create_s3_bucket = true and s3_kms_encryption_enabled = true (both defaults), the module encrypts the bucket it creates with this key instead of creating its own CMK, but only alongside create_s3_kms_key = false, which is the input that actually stops the module minting one; supplying the ARN alone changes nothing there and raises the s3_kms_key_arn_requires_create_s3_kms_key_false check. Set both when a central security team owns all KMS keys and Terraform modules are not permitted to create new ones. Because the module gates on the boolean and never on this value, the ARN itself may be computed, e.g. a KMS key created in the same configuration. On both the module-managed and the caller-supplied bucket path it also grants the n8n Pod Identity role kms:Decrypt, kms:GenerateDataKey and kms:DescribeKey on the key, which SSE-KMS requires of the requesting principal: without it every binary-data read and write returns AccessDenied even though the bucket policy and IAM policy both look correct. So set this whenever the bucket n8n uses is SSE-KMS encrypted, including a bucket you supplied yourself via existing_s3_bucket_name. Leave null (the default) and the module-managed bucket is encrypted with a module-created CMK (s3_kms_encryption_enabled = true) or SSE-S3 (s3_kms_encryption_enabled = false); a caller-supplied bucket with no override is assumed to need no key permissions of its own. The create_s3_kms_key toggle is irrelevant on the create_s3_bucket = false path: there is no module-managed bucket to encrypt, and this ARN is read for the IAM grant either way. Must be a KMS key ARN, not an alias ARN: an IAM policy Resource element does not accept an alias, so a grant written against one would silently match nothing."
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
  description = "Minimum replicas for n8n main pods. HPA will not scale below this. Also becomes the deployment's own replica count: the Helm chart renders spec.replicas unconditionally, so leaving it below the autoscaler floor would make every helm upgrade scale down and then wait for the autoscaler to climb back. At 2 or more, multi-main is enabled and requires feat:multipleMainInstances; the chart then also renders the main PodDisruptionBudget, which protects one available main during voluntary eviction. Set to 1 for Business-compatible single-main queue mode: multi-main is disabled, the HPA maximum is clamped to 1 regardless of n8n_main_hpa_max_replicas, upgrades use Recreate, and the chart renders no PodDisruptionBudget at all for the single main (chart 2.0's pdb.yaml only renders one when a second main pod can exist), so a voluntary eviction (node maintenance, for example) is unobstructed and causes downtime. The editor, REST API, and scheduled triggers are unavailable while the only main is stopped. Recreate prevents upgrade overlap, not overlap following manual pod deletion or node failure. See docs/upgrading-n8n.md."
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
  description = "Maximum replicas for n8n main pods in multi-main mode. When n8n_main_hpa_min_replicas = 1, the effective maximum is always 1, even if this input is explicitly higher. Otherwise HPA will not scale above this. The default of 6 is sized to the default node group (node_max × node_instance_type): at the default CPU requests, 6 main pods, the worker ceiling including enabled task runners, and the webhook ceiling all fit in what 6 t3.xlarge nodes can schedule. Raise this together with node_max or node_instance_type. An HPA ceiling the node group cannot hold leaves pods Pending with \"Insufficient cpu\" once the Cluster Autoscaler reaches node_max, which also slows rollouts. The module warns at plan time when the three groups are out of step; see README.md → \"Sizing autoscaling against node capacity\"."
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
  description = "When true (the default), the module creates kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook, a CPU-based HPA for the webhook processor deployment. The n8n Helm chart skips creating its own webhook HPA whenever keda.enabled is true, which this module always sets, so this module-managed HPA is otherwise the only thing that scales webhook processors at all. Set to false to bring your own autoscaling policy (e.g. a VPA, a custom-metrics HPA, or one managed outside Terraform) for the n8n-webhook-processor Deployment instead. With this false and nothing else targeting that Deployment, it stays fixed at n8n_webhook_hpa_min_replicas: the chart renders webhookProcessor.replicaCount from that same variable unconditionally, so disabling this HPA does not leave the deployment without a replica count, only without anything that changes it."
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
  description = "Maximum replicas for n8n webhook processor pods. HPA will not scale above this. The default of 4 keeps the default main (6), worker (10), and webhook ceilings, at the default db_postgresdb_pool_size, within the measured connection budget of db.t3.small (the default db_instance_class): see check.db_postgresdb_pool_size_fits_known_max_connections (database.tf) and db_postgresdb_pool_size. It still fits the default node group (node_max × node_instance_type) alongside the main and worker ceilings. Webhook processors are the cheapest pod family to scale (no task runner sidecar, 300m by default), so this is usually the first ceiling to raise once node_max goes up; raising it past 4 means checking both node capacity (the autoscaling_maxima_fit_node_group_capacity check) and the database connection budget (the pool-size check above). See n8n_main_hpa_max_replicas and README.md → \"Sizing autoscaling against node capacity\"."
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
  description = "Seconds the webhook processor HPA looks back before scaling up, via the HPA's behavior.scaleUp.stabilizationWindowSeconds. Kubernetes' own default is 0 (scale up immediately), which this module preserves by default. A short CPU spike right after a pod boots (e.g. from N8N_REINSTALL_MISSING_PACKAGES=true reinstalling community packages, see n8n_reinstall_missing_packages) can read as sustained high utilization and trigger a scale-up that a slightly longer window would absorb. Raise this (e.g. to 300) to require CPU to stay above threshold for that long before adding pods. Must be between 0 and 3600, the range the Kubernetes API enforces."
  type        = number
  default     = 0

  validation {
    condition     = var.n8n_webhook_hpa_scale_up_stabilization_window_seconds >= 0 && var.n8n_webhook_hpa_scale_up_stabilization_window_seconds <= 3600
    error_message = "n8n_webhook_hpa_scale_up_stabilization_window_seconds must be between 0 and 3600 seconds, the range the Kubernetes HPA API enforces."
  }
}

# ── Observability ─────────────────────────────────────────────────────────────

variable "n8n_metrics_enabled" {
  description = "Enable n8n's built-in Prometheus metrics endpoint. When true, the module sets N8N_METRICS=true in the n8n Helm release's env.shared, which reaches every n8n container (main, worker, webhook processor). n8n exposes /metrics on its existing HTTP port (5678) — the same port and service the chart already publishes for the UI/API. The n8n Helm chart at the currently pinned version (see n8n_chart_version) exposes no top-level metrics / serviceMonitor block of its own, so this toggle is intentionally env-var-only. Scrape configuration (Prometheus scrape annotations or a ServiceMonitor CR) is left to the caller's monitoring stack — in practice the main pod's Service is the meaningful scrape target. Defaults to false; when false the env var is omitted entirely so n8n's own defaults apply. Note that this endpoint does NOT give you a usable Bull queue depth in the multi-main topology this module deploys; see redis_exporter_enabled for that signal."
  type        = bool
  default     = false
}

variable "redis_exporter_enabled" {
  description = "Deploy a redis_exporter (one pod, plus a Service on :9121) pointed at the module's Redis. Off by default. Turn it on when you scrape Prometheus metrics: Bull queue depth is the signal KEDA scales workers on and the first thing worth looking at during an incident, and it is NOT reliably available from n8n's own /metrics in a multi-main topology (which is what this module deploys, and what every tier example uses): the queue gauge reports per-main rather than per-queue, so the figure is misleading rather than absent. Redis is the source of truth and this exporter reads it directly, along with eviction counts, connected clients and engine load. Reuses the module's own Redis endpoint and, when AUTH is active, the same token Secret n8n itself uses (the module-managed one, or your own when redis_auth_token_secret_ref is set), so it cannot drift from the queue n8n is actually running on. Scrape it via the prometheus.io annotations on the pod, or point a ServiceMonitor at the Service. Independent of n8n_metrics_enabled: they expose different things and neither implies the other."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into the exporter count expressions and die
  # with an opaque "Invalid count argument". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_exporter_image" {
  description = "Image for the optional redis_exporter. Only used when redis_exporter_enabled = true. Defaults to the upstream image pinned by tag and digest: the tag is for readability and the @sha256 digest (of the multi-arch index, so it resolves on both x86_64 and Graviton nodes) is the immutable contract, which is also what lets Kubernetes' default IfNotPresent pull policy stay safe. Override it to pull from a private mirror; keep a digest if your registry policy requires one, and refresh tag and digest together when bumping. Two things to preserve if you do override it. The image must carry a CA bundle (/etc/ssl/certs) or every TLS connection fails: the upstream image copies one in, which is what lets certificate verification stay on against ElastiCache, whose certificates are signed by the Amazon Root CA. And the module pins the container UID to 59000, matching the upstream image's own USER. Note that a pinned run_as_user WINS over whatever USER an image declares, so a custom image runs as 59000 regardless of its own default and must work as that UID: it cannot rely on files owned by another user, and run_as_non_root will not catch an image that would otherwise have run as root. On TLS: when redis_transit_encryption_enabled is set the exporter is pointed at rediss:// with verification left on, which is correct for a module-managed Redis because local.redis_host is the replication group's own AWS endpoint and the certificate covers that name. The exception is an external Redis (create_elasticache = false) reached through a friendly CNAME: the certificate names the target rather than the alias, so verification fails and the endpoint needs REDIS_EXPORTER_TLS_SERVER_NAME set to the real hostname. That is not exposed as an input yet; open an issue if you need it, and do not reach for REDIS_EXPORTER_SKIP_TLS_VERIFICATION instead."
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
  description = "Reinstall community packages that are recorded in the database but missing from a pod's local filesystem at startup. Maps to N8N_REINSTALL_MISSING_PACKAGES. n8n stores installed community packages on the pod's filesystem, which is ephemeral in EKS, so a rescheduled or newly scaled-up worker comes up without them and nodes installed via the UI fail to load on that pod. Enabling this makes every pod (main, worker, and webhook-processor) reinstall the recorded packages on boot, which is what lets community nodes work reliably in queue mode. n8n defaults this to false; when false the env var is omitted entirely so n8n's own default applies. When true, size the webhook processor above this module's defaults: every pod runs npm installs at boot and n8n rebroadcasts installs to all pods via pubsub, so a rolling restart makes every webhook pod install repeatedly at once. Against low CPU/memory this causes CPU-based HPA thrash and OOMKilled crash loops; see n8n_webhook_cpu_request, n8n_webhook_memory_limit, and docs/troubleshooting.md."
  type        = bool
  default     = false
}

variable "n8n_community_packages_registry" {
  description = "npm registry community packages are installed from (e.g. <https://npm.internal.example.com>). Maps to N8N_COMMUNITY_PACKAGES_REGISTRY, which n8n gates behind a specific licensed feature rather than a license key alone: any value other than <https://registry.npmjs.org> makes installs throw FeatureNotLicensedError unless the instance is entitled to COMMUNITY_NODES_CUSTOM_REGISTRY (`getNpmRegistry` in community-packages.service.ts). Confirm that entitlement before setting this, since an unentitled instance breaks community-package installs instead of falling back to the public registry. Point this at a private mirror to install community nodes from an internal registry instead of the public npm one, e.g. when egress to registry.npmjs.org is blocked or packages are vendored. n8n defaults to <https://registry.npmjs.org>; when this is null (the default) the env var is omitted entirely so n8n's own default applies. A mirror that requires authentication also needs N8N_COMMUNITY_PACKAGES_AUTH_TOKEN, which this module does not manage; pass it via n8n_extra_env, keeping in mind that n8n_extra_env values are stored in plaintext in the Helm release and Terraform state. Baking packages into a custom image via n8n_image_repository avoids registry access at pod start entirely."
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
  description = "Absolute path inside the n8n container that n8n scans for custom nodes at startup (e.g. \"/opt/n8n-nodes\"). Maps to N8N_CUSTOM_EXTENSIONS, and is set on every pod type (main, worker, webhook processor). This is the supported way to ship nodes baked into a custom image: since n8n 1.0 the loader no longer picks up nodes from the image's global node_modules, so a plain npm install into the image is never seen (n8n v10 migration guide, and packages/cli/src/load-nodes-and-credentials.ts). Something has to put files at this path, so either set n8n_image_repository to an image that baked them in, or mount a volume that carries them with n8n_extra_volumes and n8n_extra_volume_mounts; a path with neither behind it warns at plan time. The path must be outside /home/node/.n8n, which the chart mounts over on main pods (see the validation below). Two caveats that no Terraform input can fix. First, nodes loaded this way are registered under the package name CUSTOM, so a node whose type was n8n-nodes-example.myNode when installed from npm becomes CUSTOM.myNode, and existing workflows referencing the npm-qualified type will not resolve. Second, only one directory is exposed even though n8n accepts a semicolon-separated list, because every custom directory is registered under the same CUSTOM key and each one overwrites the last, so all but the final directory are silently dropped. Leave null (the default) to omit the env var entirely."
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
  description = "Volumes to add to the main, worker and webhook-processor pods, mapped to the chart's extraVolumes. Each entry needs a name and exactly one source: config_map, secret, or persistent_volume_claim. Those three are the sources that can carry files into a pod on their own, which is the point of the input: paired with n8n_extra_volume_mounts and n8n_custom_extensions_path, they load community nodes from a ConfigMap or a shared ReadWriteMany claim instead of from a custom image, which is the alternative to rebuilding an image for every package change. Other uses fit too, a CA bundle from a secret being the common one. default_mode is an octal string (\"0644\"), not a number, because Terraform reads a leading zero as decimal and would silently apply the wrong permissions. Volume sources beyond those three (csi, nfs, projected) are not exposed. Names must be unique, and \"data\" and \"task-runner-config\" are reserved by the chart."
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
  description = "Where the n8n container mounts the volumes declared in n8n_extra_volumes, mapped to the chart's extraVolumeMounts. Applies to the main, worker and webhook-processor pods alike, and to the n8n container only, not the task runner sidecar. Every name here must match a name in n8n_extra_volumes, which is checked at plan time rather than left to fail at pod start. read_only defaults to true, so a mount that has to be written needs to say so. Use this with n8n_custom_extensions_path to load community nodes from a volume rather than from a custom image; when a mount covers that path, the module stops warning that the path has nothing behind it."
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
  description = "Seconds a Code node task may run in a task runner before n8n aborts it. Maps to N8N_RUNNERS_TASK_TIMEOUT, set in both env.shared (every n8n container) and env.taskRunner (the runner sidecar), because n8n and the runner each apply the limit. Not to be confused with n8n_task_runner_request_timeout, which is how long n8n waits for a runner to *accept* a task rather than how long the task may then run. Defaults to null, which omits the variable so n8n's own default applies: 60 seconds on n8n 3.x. Earlier module versions pinned 300, n8n 2.x's default for JavaScript tasks; set 300 to keep that, or raise it for genuinely long-running tasks."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_task_runner_timeout == null ? true : var.n8n_task_runner_timeout > 0
    error_message = "n8n_task_runner_timeout must be greater than 0 seconds, or null to use n8n's default."
  }
}

variable "n8n_unverified_packages_enabled" {
  description = "Allow installing community packages that n8n has not verified. Maps to N8N_UNVERIFIED_PACKAGES_ENABLED. Null (the default) omits the env var so n8n's own default applies: true in n8n 2.x, false from n8n 3.0, where n8n also stops loading unverified packages that are already installed. Set this to true to keep installing and loading unverified packages on n8n 3.x. The module does not pin it, because unlike the task timeout this is n8n tightening a security default, and freezing the permissive value on every deployment's behalf is not a decision this module should make."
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
  description = "Comma-separated list of key=value pairs sent as HTTP headers with each OTLP request (e.g. `authorization=Bearer <token>,x-tenant=acme`). Use this for collector authentication or multi-tenant routing. Maps to N8N_OTEL_EXPORTER_OTLP_HEADERS. Leave null to send no extra headers. Marked sensitive so the value is redacted from CLI and plan output, but it is still a literal value: it is persisted in plaintext in Terraform state, in the Helm release, and, because chart 2.0 renders literal env.shared values into ConfigMap data loaded with envFrom, in the n8n env ConfigMaps, readable by anyone who can read ConfigMaps in the n8n namespace. For collector credentials, prefer n8n_otel_exporter_otlp_headers_secret_ref, which keeps the value out of Terraform and out of the ConfigMaps. Mutually exclusive with n8n_otel_exporter_otlp_headers_secret_ref. Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null
  sensitive   = true
}

variable "n8n_otel_exporter_otlp_headers_secret_ref" {
  description = "Existing Kubernetes Secret name and key, in the n8n namespace, holding the OTLP header string (same format as n8n_otel_exporter_otlp_headers, e.g. `authorization=Bearer <token>`). Rendered into env.shared as a secretKeyRef reference for N8N_OTEL_EXPORTER_OTLP_HEADERS, which chart 2.0 places in each n8n container's explicit env list rather than the env ConfigMap. The module only passes the name and key: the value never enters Terraform state or the Helm release. Mutually exclusive with n8n_otel_exporter_otlp_headers. key defaults to \"headers\" when omitted. The module does not verify that the Secret exists or carries the key: a missing key surfaces only as a pod stuck in CreateContainerConfigError. Ignored when n8n_otel_enabled = false."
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
  description = "List of log streaming destination objects, JSON-encoded into N8N_LOG_STREAMING_DESTINATIONS. Each entry must set type to webhook, syslog, or sentry, plus the type-specific fields documented at <https://docs.n8n.io/log-streaming/#configure-using-environment-variables> (common fields: label, enabled, subscribedEvents, anonymizeAuditMessages, circuitBreaker). Typed as any because the three destination shapes differ structurally. Marked sensitive because webhook headers and Sentry DSNs typically carry credentials. The value is still a literal value: it is persisted in plaintext in Terraform state and the Helm release, and chart 2.0 renders it into the n8n env ConfigMaps (loaded with envFrom), readable by anyone who can read ConfigMaps in the n8n namespace. For destinations that carry credentials, prefer n8n_log_streaming_destinations_secret_ref, which keeps the value out of Terraform and out of the ConfigMaps. Mutually exclusive with n8n_log_streaming_destinations_secret_ref. Ignored when n8n_log_streaming_managed_by_env = false."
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

variable "n8n_log_streaming_destinations_secret_ref" {
  description = "Existing Kubernetes Secret name and key, in var.namespace (the namespace n8n is deployed into), holding the log streaming destinations as a JSON array string (the same shape n8n_log_streaming_destinations is JSON-encoded into, e.g. `[{\"type\":\"webhook\",\"enabled\":true,\"url\":\"https://hooks.example.com/n8n\"}]`). Set enabled to true on each destination: n8n applies a destination without it as disabled, so it sends nothing. Rendered into env.shared as a secretKeyRef reference for N8N_LOG_STREAMING_DESTINATIONS, which chart 2.0 places in each n8n container's explicit env list rather than the env ConfigMap. The module only passes the name and key, so this module never writes the value to Terraform state or the Helm release, and it does not validate its contents. Populate the Secret outside Terraform to keep the value out of state entirely. Mutually exclusive with a non-empty n8n_log_streaming_destinations. key defaults to \"destinations\" when omitted. The module does not verify that the Secret exists or carries the key: a missing key surfaces only as a pod stuck in CreateContainerConfigError. Pods read the value at start, so changing it does not restart them: run a rollout restart of the n8n Deployments after you rotate it. Ignored when n8n_log_streaming_managed_by_env = false."
  type = object({
    name = string
    key  = optional(string, "destinations")
  })
  default = null

  validation {
    condition     = var.n8n_log_streaming_destinations_secret_ref == null ? true : nonsensitive(length(var.n8n_log_streaming_destinations) == 0)
    error_message = "Set at most one of n8n_log_streaming_destinations and n8n_log_streaming_destinations_secret_ref: both map to N8N_LOG_STREAMING_DESTINATIONS."
  }

  validation {
    condition = (
      var.n8n_log_streaming_destinations_secret_ref == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_log_streaming_destinations_secret_ref.name))
      && length(var.n8n_log_streaming_destinations_secret_ref.name) <= 253
    )
    error_message = "n8n_log_streaming_destinations_secret_ref.name must be a DNS-1123 subdomain of 253 characters or fewer, which is what Kubernetes requires of a Secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric (e.g. \"n8n-log-streaming\")."
  }

  validation {
    condition = (
      var.n8n_log_streaming_destinations_secret_ref == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", var.n8n_log_streaming_destinations_secret_ref.key))
      && length(var.n8n_log_streaming_destinations_secret_ref.key) <= 253
      && !contains([".", ".."], var.n8n_log_streaming_destinations_secret_ref.key)
      && !startswith(var.n8n_log_streaming_destinations_secret_ref.key, "..")
    )
    error_message = "n8n_log_streaming_destinations_secret_ref.key must be a valid Secret key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only, and not \".\", \"..\" or a name starting with \"..\", which Kubernetes rejects."
  }
}

variable "n8n_extra_env" {
  description = "Additional environment variables to inject into all n8n pods (main, worker, and webhook-processor), converted into the Helm chart's env.shared map (chart 2.0's flat NAME: value model; n8n.tf's local.n8n_env_shared merges it in last). Each entry is an object with name and value string attributes. Duplicate names are rejected at plan time -- not last-wins -- so each variable may be set only once; the conversion to a map can never silently drop or collapse an entry. To prevent silently breaking the deployment, an entry is also rejected when its name collides with a connection, identity, storage, license, or topology variable the module manages: any name starting with DB_, QUEUE_, N8N_RUNNERS_, N8N_EXTERNAL_STORAGE_S3_, N8N_MULTI_MAIN_, or AWS_, plus names like N8N_ENCRYPTION_KEY, N8N_LICENSE_ACTIVATION_KEY, N8N_PORT, and EXECUTIONS_MODE. A name the chart itself computes from its own values (N8N_PORT, N8N_EDITOR_BASE_URL, N8N_WEBHOOK_URL, and everything covered by those prefixes) fails the Helm render outright even if this guard somehow missed it (chart 2.0's n8n.validateEnv); this validation just surfaces that at plan time instead, with a message naming the dedicated input to use. Env vars n8n has deprecated and warns about on every start (N8N_AVAILABLE_BINARY_DATA_MODES, and WEBHOOK_URL from n8n 2.30.0) are rejected too, with their own error; the module sets WEBHOOK_URL itself for an image that may predate n8n 2.30.0. NODE_OPTIONS is additionally reserved only while n8n_node_max_old_space_size_mb is set: it is a whole flag string rather than a single setting, and the chart never computes it itself, so a caller entry would silently replace the module's --max-old-space-size wholesale in this module's own env.shared merge() rather than adding to it -- this guard is the only protection, since there is no chart-side render failure to fall back on for this one. With that input null the module emits no NODE_OPTIONS and callers may set it freely. Use the dedicated module inputs for those. Do not put secret values here, because they render into the Helm release and are stored in plaintext in Terraform state; instead pass a *_FILE companion (e.g. a name ending in _FILE) pointing at a mounted Kubernetes secret, or use n8n credentials. Values render into the chart's env ConfigMaps, loaded with envFrom, so they are readable by anyone who can read ConfigMaps in the namespace, and Kubernetes does not expand $(VAR) references in them: write the full value instead. (Chart 2.0's env maps also accept a value that is a reference object with exactly one of secretKeyRef, configMapKeyRef, fieldRef or resourceFieldRef, but this variable's value attribute is a plain string, so that capability is not reachable through this input.) Example: [{name = \"N8N_DEFAULT_LOCALE\", value = \"de\"}]."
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
    PEM-encoded CA certificate(s) the n8n containers trust for outbound TLS in
    addition to Node's built-in roots. Use it when egress passes through a
    TLS-inspecting proxy, or n8n calls endpoints signed by a private CA. The
    module stores the PEM in a module-managed Secret (public certificates only;
    a private key block is rejected at plan time), mounts it read-only at
    /etc/n8n-certs/ca-bundle.crt on main, worker and webhook-processor pods and
    sets NODE_EXTRA_CA_CERTS to that path. Changing the PEM rolls the pods
    through a checksum annotation, because Node reads the file once at start.

    Applies to the n8n containers only. The task runner sidecar's JavaScript
    runner is a separate container and does not inherit it; see
    docs/tls-proxy.md. Proxy routing itself (HTTP_PROXY, HTTPS_PROXY, NO_PROXY)
    stays in n8n_extra_env.

    While set, n8n_extra_env, n8n_worker_extra_env and n8n_worker_pools[*].extra_env
    may not set NODE_EXTRA_CA_CERTS, n8n_extra_volumes may not use the volume
    name "ca-bundle", and n8n_extra_volume_mounts may not use the mount path
    /etc/n8n-certs/ca-bundle.crt. Null (the default) leaves all three free.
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
    Existing Kubernetes Secret containing n8n credential overwrite JSON. The
    module mounts only the selected key, read-only, at
    /etc/n8n/credentials-overwrite/<key> on main, worker, and webhook-processor
    pods and sets CREDENTIALS_OVERWRITE_DATA_FILE to that path. name is the
    Secret's name in var.namespace; key defaults to
    "credentials-overwrite.json". The module accepts only this reference and
    never reads the JSON, so the payload does not enter this module's Helm values
    or managed resources. If Terraform creates the Secret, its payload can still
    enter the caller's state.

    n8n reads the file at startup. Updating the caller-managed Secret does not
    roll pods, and the module cannot add a content checksum without reading the
    payload into state. After each rotation, manually restart n8n-main,
    n8n-worker, and n8n-webhook-processor. CREDENTIALS_OVERWRITE_PERSISTENCE is
    intentionally outside this file-based feature.

    When this input is set, n8n_extra_env may not set
    CREDENTIALS_OVERWRITE_DATA or CREDENTIALS_OVERWRITE_DATA_FILE,
    n8n_extra_volumes may not use the reserved name "credentials-overwrite",
    and n8n_extra_volume_mounts may not use the reserved mount path
    "/etc/n8n/credentials-overwrite". Null preserves the escape-hatch behavior
    and rendered Helm values from before this input existed.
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
  description = "Grants the n8n pod's existing Pod Identity role (aws_iam_role.s3) permission to read AWS Secrets Manager, so n8n's own External Secrets feature can use authMethod = autoDetect with no static AWS keys. Default false: no IAM policy, no attachment, no plan diff for an existing deployment. This only prepares the IAM plumbing; connecting the AWS Secrets Manager provider itself is a manual step in the n8n UI (Settings -> External Secrets), and ingested secrets are also governed by n8n_external_secrets_enabled and the feat:externalSecrets licence entitlement."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_external_secrets_aws_secret_names" {
  description = "Secrets Manager secret names (not ARNs) the pod role above may read via secretsmanager:GetSecretValue, resolved with data.aws_secretsmanager_secret and used to build that policy's Resource list. Required, non-empty, when n8n_external_secrets_aws_enabled = true: since n8n's AWS provider enumerates every secret it can see with no server-side filter, an empty or wildcard allow-list would be a silent full-account grant rather than a convenience default. Wildcards (* or ?) are rejected for the same reason: a secret's ARN carries a random six-character suffix Terraform cannot predict, so a caller reaching for a name-?????? pattern to work around that is exactly the case this input exists to prevent. Ignored while n8n_external_secrets_aws_enabled = false."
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
  description = "Minimum worker replicas. KEDA keeps at least this many workers running even when the queue is empty, including 0 (KEDA scales the worker Deployment to zero natively). The chart's own queueMode.workerReplicaCount is floored at 1 by n8n.tf regardless of this value, so the worker Deployment and its ScaledObject always render; this value only feeds keda.worker.minReplicaCount, KEDA's own floor. Chart >= 1.13.0 leaves the worker Deployment's replica count to the autoscaler once it owns it (the module always sets non-empty keda.worker.triggers), so the workerReplicaCount floor only sets spec.replicas directly on a chart older than 1.13.0. On a chart older than 1.13.0, the floored value is written as spec.replicas on every Helm upgrade, so an upgrade can reset a larger live worker count down to it and KEDA scales back above it only when queue demand requires it."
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
  description = "Pause KEDA autoscaling of the worker Deployment (sets autoscaling.keda.sh/paused on the worker ScaledObject, chart's keda.worker.pause, n8n-io/n8n-hosting#177). While paused, KEDA stops reconciling and workers hold their current replica count, or n8n_worker_keda_paused_replica_count when that is also set. Use for a maintenance window or to drain the queue ahead of a migration without disabling KEDA outright. Applies to the chart's default worker Deployment only: n8n_worker_pools pools have their own ScaledObjects and keep scaling on their own queues. Requires chart 1.13.0 or newer (the module default); a plan-time warning fires otherwise. The worker Deployment and its ScaledObject always render regardless of n8n_worker_keda_min_replicas, since n8n.tf floors queueMode.workerReplicaCount at 1 independently of that value, so there is always a ScaledObject for these annotations to land on. The key shipped in chart 1.12.0, but that release still sets the worker's spec.replicas on every Helm upgrade, so a later apply while paused can write the floor back over the held count."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_worker_keda_paused_replica_count" {
  description = "Replica count the worker Deployment holds while n8n_worker_keda_pause is true (sets autoscaling.keda.sh/paused-replicas, the chart's keda.worker.pausedReplicaCount). Null (the default) freezes workers at whatever count they had when paused. 0 scales workers to zero, e.g. to stop consuming jobs while they queue in Redis ahead of a migration. Ignored, with a plan-time warning, when n8n_worker_keda_pause is false. While paused, an explicit count above n8n_worker_keda_max_replicas replaces that maximum in the plan-time node-capacity and database connection-budget warnings. A null count is assumed to be within the maximum, so workers already held above it when paused are not warned about."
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
    Pod-level DNS settings applied to the main, worker and webhook-processor pods
    (the chart's top-level `dnsConfig`, rendered into all three pod specs).
    Defaults to null, which omits the block entirely and leaves Kubernetes'
    defaults in place, so this is a no-op unless set.

    THE REASON THIS EXISTS: Kubernetes injects `options ndots:5` plus four search
    domains into every pod. A name with FEWER than 5 dots is tried against every
    search domain BEFORE being tried as written. Every AWS endpoint n8n talks to
    that has 4 dots or fewer therefore costs FIVE DNS queries, four of them
    guaranteed NXDOMAIN. Measured on a 246-pod deployment at roughly 670 req/s:
    12,794 DNS queries/s sustained, peaking at 15,098 (22.5 per HTTP request),
    of which 80.0% were NXDOMAIN, which is exactly the predicted 4-in-5. That
    volume saturated the cluster's two CoreDNS replicas and produced
    `getaddrinfo EAI_AGAIN` on S3 writes, surfacing to callers as HTTP 500s.

    Which endpoints are affected depends only on their dot count:
      s3.<region>.amazonaws.com bucket endpoints   4 dots  -> amplified 5x
      <svc>.<ns>.svc.cluster.local                 4 dots  -> amplified 5x
      RDS/Aurora writer endpoints                  5 dots  -> not amplified
      ElastiCache endpoints                        6 dots  -> not amplified

    The standard remedy is `ndots: 1`, which makes any name containing at least
    one dot resolve directly and cuts DNS volume roughly 5x. It is safe here
    because this module addresses every in-cluster dependency by FQDN already;
    bare single-label names (0 dots) still use the search path unchanged:

      n8n_dns_config = {
        options = [{ name = "ndots", value = "1" }]
      }

    Setting `ndots` lower than the longest bare name you rely on will break that
    name's resolution, so if you add your own single-label service references,
    either write them as FQDNs or leave this unset.

    Nameservers are validated as plain IPv4 or IPv6 addresses, at most 3,
    matching the limits the Kubernetes pod spec enforces at admission.

    Search domains are validated to Kubernetes' relaxed rules
    (RelaxedDNSSearchValidation, on by default since 1.33 and GA in 1.34):
    lowercase RFC 1123 subdomains of at most 253 characters, underscores
    permitted, and a bare "." accepted. Clusters on 1.32 or older validate
    strictly at admission, unless the RelaxedDNSSearchValidation feature
    gate is enabled by hand, and reject "." and underscore-containing
    domains even though this module's plan accepts them.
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
  description = "Additional environment variables injected into worker pods only, converted into the Helm chart's env.worker map (chart 2.0's flat NAME: value model for worker pods; queueMode.workerExtraEnv before it). Use this for worker-only tuning that must not reach main or webhook-processor pods; n8n_extra_env is the equivalent for all three. This reaches every worker, the chart's own unlabelled deployment and each n8n_worker_pools pool alike, because they render from one shared pod template; a pool's own extra_env is applied after this and wins on a repeated name. Set it here for tuning that should apply pool-wide, and on the pool for tuning that should not. N8N_WORKER_POOL_NAME is rejected here along with the other module-managed names: pool membership is owned by n8n_worker_pools, which also builds the queue and the KEDA scaler that go with it, and pinning the chart's own worker deployment to a pool through this input would leave those workers consuming a pool queue that nothing scales. Rejected at plan time for the same module-managed names as n8n_extra_env, and for the same deprecated names (N8N_AVAILABLE_BINARY_DATA_MODES and WEBHOOK_URL) with their own error. Like n8n_extra_env, values render into the chart's env ConfigMap, so Kubernetes does not expand $(VAR) references in them."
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
  description = "EARLY ALPHA, SUBJECT TO CHANGE WITHOUT NOTICE: tracks n8n's own worker pools feature and the chart support for it, both alpha upstream. Labelled worker pools to run beside the chart's own unlabelled worker deployment. Each entry becomes one queueMode.workerGroups entry in the Helm release, which renders one Deployment (identical to the chart's worker pods but carrying N8N_WORKER_POOL_NAME) and one KEDA ScaledObject watching that pool's own `jobs-<name>` queue, so a pool autoscales on its own backlog rather than the default queue's. Requires an n8n_chart_version whose chart supports queueMode.workerGroups: that feature (n8n-io/n8n-hosting#189) is merged to the chart's preview/worker-pools branch but not released to a numbered chart version, and an older chart accepts the key and renders nothing for it, so a precondition on the Helm release fails the plan for every chart version except a prerelease tagged `preview.*` (taken at the caller's word) or one attested with n8n_worker_pools_chart_verified. An official preview build can be published from that branch's Preview chart GitHub Action (n8n-io/n8n-hosting#191) to oci://ghcr.io/n8n-io/n8n-helm-chart, this variable's default n8n_chart_repository. It must be chart major 2 or higher (e.g. 2.0.0-preview.workerpools.1), and no such build exists until that branch is rebased onto chart 2.0, so pools cannot currently be deployed. A pool's extra_env is still passed in the pre-2.0 list shape and is not verified against any chart 2.x build. See examples/worker-pools/README.md for the exact command and a private-mirror fallback. A pool's extra_env is rejected at plan time for the same module-managed and deprecated names as n8n_worker_extra_env, and for N8N_WORKER_POOL_NAME, which the pool's name owns."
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
  description = "Attests that n8n_chart_version, whatever repository it resolves from, renders queueMode.workerGroups. Only consulted when n8n_worker_pools is non-empty and n8n_chart_version is NOT exempt automatically; the only automatic exemption is a prerelease segment starting with \"preview.\" (such as 2.0.0-preview.workerpools.1), the tag the preview/worker-pools branch's own `Preview chart` GitHub Action publishes. Every other version -- a numbered release, an upstream release candidate matching \"-rc.<N>\" (such as 2.0.0-rc.1), a \"-beta.N\" or \"-alpha.N\" build, or anything else cut from main -- is not exempt and requires this attestation, because main does not carry queueMode.workerGroups regardless of what its prerelease tag is named. This exists for the one case a tag can't cover: a private mirror serving a numbered version you have already built with the feature (n8n-io/n8n-hosting#189) baked in, so you would rather not tag your own build as a prerelease. Setting this to true is a one-time promise, not an automated guarantee: nothing re-checks it if n8n_chart_version later changes to point at a different, unverified chart, so treat a bump to this variable's pinned version with the same scrutiny as setting this flag the first time. Leave it false once n8n-io/n8n-hosting#189 merges to main and a real numbered floor replaces this guard entirely (n8n-io/terraform-aws-n8n#125 tracks that)."
  type        = bool
  default     = false
  nullable    = false
}
