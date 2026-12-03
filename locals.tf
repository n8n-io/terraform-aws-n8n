# ── Locals ────────────────────────────────────────────────────────────────────
# Shared values derived from inputs: input aliases, the common tag set every
# taggable resource merges in, and the deterministic S3 bucket name.

locals {
  # Aliases for inputs so the rest of the module can reference them uniformly.
  # Formerly sourced from the sibling prerequisites workspace via
  # data.terraform_remote_state.
  aws_region   = var.aws_region
  cluster_name = var.cluster_name
  n8n_domain   = var.n8n_domain

  # The EKS cluster every other file reads. Resolves to the module-managed
  # cluster (create_eks = true, the default) or to existing_eks_cluster_name
  # via data.aws_eks_cluster.existing (eks.tf) otherwise, the same pattern
  # local.namespace_name and local.s3_bucket_arn already use. cluster_name
  # above stays a separate thing: it names *this module's own* resources
  # (IAM role suffixes, the generated S3 bucket name), not the EKS cluster
  # itself, and keeps meaning that on both create_eks paths.
  eks_cluster_name     = var.create_eks ? aws_eks_cluster.n8n[0].name : data.aws_eks_cluster.existing[0].name
  eks_cluster_endpoint = var.create_eks ? aws_eks_cluster.n8n[0].endpoint : data.aws_eks_cluster.existing[0].endpoint
  eks_cluster_ca_data  = var.create_eks ? aws_eks_cluster.n8n[0].certificate_authority[0].data : data.aws_eks_cluster.existing[0].certificate_authority[0].data

  # Every hostname n8n answers on, primary first. Single source of truth for the
  # ACM certificate's name list, the Route 53 validation records, the alias
  # records, and the Ingress host rules, so those four cannot drift apart.
  # n8n_domain stays first and canonical: it is what n8n advertises.
  #
  # Lowercased because ACM stores certificate names in lowercase: the
  # validation-record lookups in dns.tf match each name against the
  # certificate's computed domain_validation_options, and a mixed-case input
  # would never match, failing the apply with an error that does not name the
  # cause. Kubernetes also rejects uppercase Ingress hosts. DNS itself is
  # case-insensitive, so normalizing here changes nothing a caller can observe.
  acm_domain_names = distinct(concat(
    [lower(var.n8n_domain)],
    [for d in var.n8n_additional_domains : lower(d)],
  ))
  vpc_id          = var.vpc_id
  private_subnets = var.private_subnets
  public_subnets  = var.public_subnets
  vpc_cidr_block  = var.vpc_cidr_block
  certificate_arn = var.route53_zone_id != null ? aws_acm_certificate_validation.n8n[0].certificate_arn : var.certificate_arn

  # Service coordinates the Helm chart creates. Named here so the module-managed
  # Ingress and the outputs a bring-your-own Ingress consumes cannot drift apart.
  n8n_service_name         = "n8n-main"
  n8n_webhook_service_name = "n8n-webhook-processor"
  n8n_service_port         = 5678

  # Path prefixes that must reach the webhook processors rather than the mains.
  #
  # The module runs the chart with disableProductionWebhooksOnMainProcess = true,
  # which in n8n disables five endpoint families on the main pods
  # (packages/cli/src/abstract-server.ts, where the `if (this.webhooksEnabled)` block
  # registers handlers for form, webhook, form-waiting, webhook-waiting and mcp),
  # plus the two fixed callback paths described below.
  # Any of them left routed to n8n-main returns 404: waiting webhooks never
  # resume, Form Trigger nodes break, and MCP server triggers are unreachable.
  #
  # The first four mirror charts/n8n/templates/ingress-webhook.yaml in
  # n8n-io/n8n-hosting, the upstream reference for this split. /mcp is not in
  # that template: the chart omits it even though n8n registers the live MCP
  # handler in the same block disableProductionWebhooksOnMainProcess disables,
  # so a chart-only deployment leaves /mcp pointed at pods that cannot serve it.
  # Trailing slashes are omitted (the chart writes "/webhook/"): under pathType Prefix the AWS Load Balancer Controller
  # expands "/webhook" to match both the bare prefix and "/webhook/*", so the
  # slashless form is a superset and cannot regress a bare-prefix request.
  #
  # The Slack and Telegram human-in-the-loop callbacks are NOT under
  # /webhook-waiting. The same `if (this.webhooksEnabled)` block registers them
  # by appending a suffix to the endpoint name with no slash
  # (SLACK_HITL_WEBHOOK_SUFFIX = "-slack", TELEGRAM_HITL_WEBHOOK_SUFFIX =
  # "-telegram", packages/core/src/utils/hitl-callback-reference.ts), giving the
  # fixed paths /webhook-waiting-slack and /webhook-waiting-telegram. Under
  # pathType Prefix, "/webhook-waiting" matches "/webhook-waiting" and
  # "/webhook-waiting/*" only, so each callback needs its own entry or it falls
  # through to the catch-all and n8n-main answers 404 (#211).
  #
  # So this list is not only the five prefix families: n8n also registers
  # fixed-path routes in that block. tests/scripts/check-webhook-routes.sh
  # compares this list with that block in CI, at the n8n version the pinned
  # chart ships, and fails when a route has no entry (#213). It cannot see a
  # custom n8n_image_tag: for an n8n version newer than the chart's
  # appVersion, re-read the whole block for new routes rather than assuming
  # the five families cover them.
  #
  # Append new entries at the end. The list is exposed as the
  # n8n_webhook_path_prefixes output, so reordering it moves entries a caller
  # may read by position. Order does not affect routing. No entry matches a
  # path another entry matches, because Prefix matching works on whole path
  # elements, and the "/" catch-all is declared after this list in n8n.tf.
  # The AWS Load Balancer Controller also sorts Prefix paths longest first
  # before assigning rule priority, from v2.4.3 on. var.lbc_chart_version
  # accepts older charts, where rules keep the declared order instead.
  n8n_webhook_path_prefixes = [
    "/webhook",
    "/webhook-waiting",
    "/form",
    "/form-waiting",
    "/mcp",
    "/webhook-waiting-slack",
    "/webhook-waiting-telegram",
  ]

  # Single source of truth for var.alb_ssl_policy's default, so the
  # create_ingress = false tuning check (n8n.tf) can compare against it
  # without a second hardcoded copy of the literal. variable "default" values
  # must themselves be constant literals (no references to locals allowed),
  # so variables.tf keeps its own copy of this string; keep the two in sync
  # when changing either.
  alb_ssl_policy_default = "ELBSecurityPolicy-TLS13-1-2-2021-06"

  # Annotations on the module-managed Ingress. Callers override any of these,
  # and add controller features the module has no opinion on (WAF ACL, subnet
  # pinning, access logs, ALB group sharing), through var.ingress_annotations.
  # Last write wins.
  ingress_default_annotations = {
    "kubernetes.io/ingress.class"               = "alb"
    "alb.ingress.kubernetes.io/scheme"          = var.ingress_scheme
    "alb.ingress.kubernetes.io/target-type"     = "ip"
    "alb.ingress.kubernetes.io/certificate-arn" = local.certificate_arn
    "alb.ingress.kubernetes.io/listen-ports"    = jsonencode([{ HTTP = 80 }, { HTTPS = 443 }])
    "alb.ingress.kubernetes.io/ssl-redirect"    = "443"
    "alb.ingress.kubernetes.io/ssl-policy"      = var.alb_ssl_policy

    "alb.ingress.kubernetes.io/load-balancer-attributes" = "idle_timeout.timeout_seconds=300"

    # Session stickiness pins each browser to the same main pod for 3 hours.
    # Without it, WebSocket connections break as the ALB round-robins between
    # main pods. Overriding this key drops that guarantee.
    "alb.ingress.kubernetes.io/target-group-attributes" = "stickiness.enabled=true,stickiness.lb_cookie.duration_seconds=10800,deregistration_delay.timeout_seconds=30"

    "alb.ingress.kubernetes.io/healthcheck-path" = "/healthz"
  }

  # Whether the module creates the n8n Ingress. False with create_ingress =
  # false, and also in infrastructure-only mode (create_kubernetes_resources
  # = false), where the module creates no Kubernetes API resources (EKS
  # add-ons still follow create_eks and create_ebs_csi). The Ingress, the
  # Route 53 alias records behind it (dns.tf), the alb_hostname output and
  # most Ingress check blocks (n8n.tf) read this one local. The exception is
  # alb_ssl_policy_not_overridden_by_annotations, which was never gated on
  # create_ingress and reads var.create_kubernetes_resources directly.
  ingress_managed = var.create_kubernetes_resources && var.create_ingress

  # Source restrictions on the ALB security group LBC creates. Each key is
  # omitted entirely when its input is empty, so the default keeps LBC's own
  # default of 0.0.0.0/0 and no existing deployment sees a plan diff.
  #
  # Dropping the key is a cleanliness choice, not a safety one. LBC keys its
  # 0.0.0.0/0 default off the *parsed* CIDR and prefix list sets being empty
  # rather than off the annotations being absent, so rendering an empty value
  # would behave identically. Verified live against LBC v3.5.0: an Ingress
  # carrying inbound-cidrs="" still gets 0.0.0.0/0 on every listen port.
  #
  # Both annotations are ignored by LBC when alb.ingress.kubernetes.io/security-groups
  # is set, because the caller then owns the security group. The check block in
  # n8n.tf warns about that combination rather than failing: a silently
  # unrestricted ALB is the failure mode worth surfacing.
  ingress_source_restriction_annotations = merge(
    length(var.alb_inbound_cidrs) > 0 ? {
      "alb.ingress.kubernetes.io/inbound-cidrs" = join(",", var.alb_inbound_cidrs)
    } : {},
    length(var.alb_inbound_prefix_list_ids) > 0 ? {
      "alb.ingress.kubernetes.io/security-group-prefix-lists" = join(",", var.alb_inbound_prefix_list_ids)
    } : {},
  )

  # var.ingress_annotations stays last: it is documented as the unconditional
  # last-write-wins escape hatch, and inbound-cidrs was a documented use of it
  # before alb_inbound_cidrs existed. Rejecting that key here (the n8n_extra_env
  # approach) would fail the plan for callers who already locked their ALB down
  # the only way the module offered. Setting both raises a check warning.
  ingress_annotations = merge(
    local.ingress_default_annotations,
    local.ingress_source_restriction_annotations,
    var.ingress_annotations,
  )

  # ── Redis topology selection ───────────────────────────────────────────────
  # Three independent features all require aws_elasticache_replication_group,
  # each for an unrelated reason: automatic failover and auth_token are only
  # available on that resource type, and so is kms_key_id. Naming the
  # disjunction once keeps the two resources in redis.tf provably mutually
  # exclusive. Written inline in both counts, the pair would be two
  # expressions that have to be kept each other's exact negation by hand, and
  # getting that wrong means either two caches or none.
  #
  # None of the three drags in another: a caller who opts into a CMK does not
  # also get a second node or transit encryption, and a caller who asks only
  # for HA does not also get a CMK. See the doc comment above
  # aws_elasticache_replication_group.n8n in redis.tf for every reachable
  # combination.
  redis_needs_replication_group = (
    var.redis_high_availability_enabled
    || var.redis_transit_encryption_enabled
    || var.redis_kms_encryption_enabled
  )

  # Chart fragment carrying QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD, merged into the
  # redis values below rather than set inline. Empty when the input is null,
  # which is the default, so the rendered values stay byte-identical for every
  # existing release and the chart's own 10000 continues to apply. Same reason
  # passwordSecret is merged rather than set to an explicit null.
  redis_timeout_values = (
    var.n8n_redis_timeout_threshold == null
    ? {}
    : { timeout = var.n8n_redis_timeout_threshold }
  )

  # ── Redis connection coordinates ───────────────────────────────────────────
  # What n8n and KEDA actually connect to, abstracted over the three sources so
  # the Helm values, the KEDA triggers and the redis_endpoint output cannot
  # drift apart:
  #
  #   create_elasticache = false     → the caller's own Redis (var.redis_host)
  #   redis_needs_replication_group  → the replication group's primary
  #                                    endpoint, a name AWS repoints at the
  #                                    surviving node on failover
  #   otherwise                      → the single cache node's address
  #
  # Branching on the variables rather than try()/coalesce() over both resources:
  # the variables are known at plan time, so the unselected resource's [0] is
  # never indexed. try() would also mask a genuine error in the live branch as a
  # silent fallback to the dead one.
  #
  # Shadowing var.redis_host / var.redis_port with locals of the same name is
  # deliberate and matches local.certificate_arn above: consumers read the
  # local, and the local is the only place the choice is made.
  redis_host = (
    var.create_elasticache
    ? (
      local.redis_needs_replication_group
      ? aws_elasticache_replication_group.n8n[0].primary_endpoint_address
      : aws_elasticache_cluster.n8n[0].cache_nodes[0].address
    )
    : var.redis_host
  )

  # Both module-managed topologies listen on 6379, so var.redis_port only ever
  # describes an endpoint the module did not create.
  redis_port = var.create_elasticache ? 6379 : var.redis_port

  # Extra KEDA Redis trigger metadata needed once the queue backend enforces TLS
  # and an AUTH token. Empty on every other path, so the rendered ScaledObject
  # stays byte-identical to what existing releases already run.
  #
  # passwordFromEnv does not carry the token. It names an environment variable,
  # and KEDA resolves it against the *scale target's* pod spec, specifically
  # containers[0], since the ScaledObject sets no envSourceContainerName. On the
  # worker Deployment containers[0] is `n8n-worker` (task-runner is a sidecar
  # after it), and that is the container the chart already gives
  # QUEUE_BULL_REDIS_PASSWORD to via secretKeyRef. KEDA follows the secretKeyRef
  # rather than requiring a literal value, so the token reaches the scaler
  # without ever appearing in the ScaledObject manifest.
  #
  # That resolution needs KEDA to be able to read Secrets outside its own
  # namespace. The KEDA chart allows it by default (permissions.operator and
  # permissions.metricServer both have restrict.secret = false); setting
  # KEDA_RESTRICT_SECRET_ACCESS=true on the operator would break this path.
  # modules/controllers/keda.tf installs the chart without overriding those values.
  #
  # The two halves are gated separately because the migration's middle state
  # separates them. In transit_encryption_mode = preferred the endpoint speaks
  # TLS but has no token, so KEDA needs enableTLS and must NOT be told to look
  # for a password: passwordFromEnv naming an environment variable that does not
  # exist resolves to an empty credential, and the trigger then authenticates
  # against a server with no password configured. Once the group reaches
  # required the token exists and both halves apply.
  #
  # username is the exception to the FromEnv treatment above, deliberately. It is
  # not a credential, so there is nothing gained by keeping it out of the
  # manifest, and a literal removes the dependency on KEDA resolving it: the
  # scaler's field is declared
  # `Username string keda:"name=username, order=triggerMetadata;resolvedEnv;authParams"`,
  # so both forms work, and the literal is the one that cannot be broken by the
  # chart changing how it renders QUEUE_BULL_REDIS_USERNAME.
  keda_redis_auth_metadata = merge(
    local.redis_tls_active ? { enableTLS = "true" } : {},
    local.redis_auth_active ? { passwordFromEnv = "QUEUE_BULL_REDIS_PASSWORD" } : {},
    local.redis_username_value != null ? { username = local.redis_username_value } : {},
  )

  # Rolls main, worker and webhook processor pods when the AUTH token changes.
  # Lifted out of the Helm values for the same reason keda_redis_auth_metadata
  # is: helm_release.values is unknown at plan time (it embeds the Redis
  # endpoint), so this is the layer where the contract is assertable. See the
  # long comment at the merge site in n8n.tf for why the chart's own
  # checksum/secret cannot cover a Secret created outside the chart.
  # Also gated on redis_auth_token_secret_ref being null: with a caller-managed
  # Secret the module never reads the token's value (that is the point of the
  # input), so there is nothing here to hash, and local.redis_auth_token_value
  # resolves to null on that path (see below).
  redis_pod_annotations = (local.redis_auth_active && var.redis_auth_token_secret_ref == null) ? {
    "checksum/redis-auth-token" = sha256(local.redis_auth_token_value)
  } : {}

  # Single seam the Helm values merge (n8n.tf) reads for forced-rollout
  # annotations. Only the Redis AUTH token needs one today: the PostgreSQL CA
  # bundle is part of the chart's own ConfigMap (local.postgres_ssl_ca_values),
  # which the chart's checksum/config annotation already hashes. A future
  # source merges in here, so no two sources set the top-level podAnnotations
  # key separately and clobber each other.
  n8n_pod_annotations = merge(
    local.redis_pod_annotations,
    # The Secret is mounted with subPath, which never receives Secret updates,
    # so a changed PEM reaches a pod only when the pod restarts (and Node reads
    # the file only at start anyway). The hash (never the PEM) rolls the pods.
    var.n8n_extra_ca_pem == null ? {} : { "checksum/extra-ca" = sha256(trimspace(var.n8n_extra_ca_pem)) },
  )

  # The two arguments the staged HA -> HA+TLS migration needs, lifted here for
  # the same testability reason as the two locals above, though the mechanism
  # differs. Both are Optional+Computed on the replication group, so a plan that
  # leaves either unset renders it as "known after apply" rather than null, and
  # `aws_elasticache_replication_group.n8n[0].apply_immediately == null` fails
  # with "Unknown condition value" instead of passing. A concrete value IS
  # assertable on the resource, so the tests read the resource where the value
  # is set and these locals where the contract is that nothing is set at all.
  #
  # That contract is the point: every deployment already on a replication group
  # re-plans against this version of the module, and writing a default onto
  # either argument would show them an in-place Redis update that changes
  # nothing. Gated on redis_managed_tls_active (not redis_tls_active), since
  # transit_encryption_mode is a property of the replication group this module
  # manages and has no meaning against an external Redis.
  redis_transit_encryption_mode = local.redis_managed_tls_active ? var.redis_transit_encryption_mode : null

  # A plain passthrough, deliberately NOT the `? x : null` shape used above.
  # Both ElastiCache resources declare apply_immediately Optional+Computed and
  # never read it back from AWS, so a null config keeps whatever is in state.
  # Verified live (PR #107): set the input true, apply, unset it, and the
  # resource stayed at true with no plan diff, while the provider's update
  # path sends `d.Get("apply_immediately")`, the stale true, on every later
  # modification. An explicit false is the only way to turn it back off. The
  # cost is a one-time state-only `+ apply_immediately = false` on deployments
  # created before this line; the provider makes no API call for that
  # attribute alone.
  redis_apply_immediately = var.redis_apply_immediately

  # Whether the endpoint n8n is being pointed at actually speaks TLS. True on
  # either path now: the module-managed replication group with
  # redis_transit_encryption_enabled, or an external Redis (create_elasticache
  # = false) the caller has flagged as TLS-only via the same variable: the
  # module does not manage that endpoint, so this is a declaration from the
  # caller rather than something the module provisions or verifies.
  redis_tls_active = var.redis_transit_encryption_enabled

  # Narrower than redis_tls_active: true only when the module itself is the one
  # putting TLS on a replication group it manages. Gates the arguments that are
  # properties of THAT resource specifically (transit_encryption_mode) rather
  # than of "is this endpoint encrypted" in general, which redis_tls_active
  # already answers for both paths.
  redis_managed_tls_active = var.create_elasticache && var.redis_transit_encryption_enabled

  # Whether there is an AUTH token to wire up at all, and where it comes from.
  #
  #   create_elasticache = true   gated on redis_managed_tls_active AND
  #                               transit_encryption_mode == "required", because
  #                               AWS returns InvalidParameterValue: The AUTH
  #                               token modification is only supported when
  #                               encryption-in-transit is enabled, and that
  #                               means "required" specifically, not "preferred"
  #                               with TransitEncryptionEnabled already true.
  #                               Confirmed live on a throwaway group, both as a
  #                               standalone modify and bundled into the same
  #                               call as the move to required; both were
  #                               rejected identically. Gating the whole
  #                               credential on this is what makes the staged
  #                               migration expressible as ordinary variable
  #                               changes: the first apply moves the group to
  #                               preferred and rolls the pods onto TLS with no
  #                               credential, which preferred accepts; the
  #                               second moves it to required and lets the token
  #                               land behind it. A first-time create is
  #                               unaffected, since the mode defaults to
  #                               "required".
  #   create_elasticache = false  true whenever the caller supplied
  #                               redis_auth_token OR redis_auth_token_secret_ref.
  #                               The module cannot generate a credential for
  #                               infrastructure it does not provision, and an
  #                               external Redis with AUTH does not carry
  #                               AWS's TLS-before-AUTH constraint, so this is
  #                               a plain presence check either way.
  redis_auth_active = (
    var.create_elasticache
    ? (local.redis_managed_tls_active && var.redis_transit_encryption_mode == "required")
    : (var.redis_auth_token != null || var.redis_auth_token_secret_ref != null)
  )

  # The credential value that actually reaches the Kubernetes Secret this
  # module writes, resolving both module-known sources the same way
  # local.redis_host resolves the endpoint: branching on the variables (known
  # at plan time) rather than try()/coalesce() over the resource, so the
  # unselected branch's [0] is never indexed. null when
  # redis_auth_token_secret_ref is set: the value then lives in the caller's
  # own Secret, which the module never reads, and kubernetes_secret.n8n_redis
  # is not created on that path (n8n.tf), so this local has no consumer there
  # either.
  redis_auth_token_value = (
    var.create_elasticache
    ? try(random_password.redis_auth_token[0].result, null)
    : var.redis_auth_token
  )

  # The ACL username, resolved to null on the module-managed path so "ignored
  # when create_elasticache = true" means the value genuinely never reaches
  # anything, the same treatment local.db_logs_kms_key_arn gives an ignored key.
  # An ElastiCache AUTH token authenticates as Redis's default user and the
  # service has no username concept, so passing one there would break a
  # connection that works.
  redis_username_value = var.create_elasticache ? null : var.redis_username

  # Bull's own default prefix, mirrored here (rather than left as a literal
  # at each of the two KEDA listName call sites) so n8n.tf's env var, the
  # chart's redis.prefix value, and KEDA's listName all read from one
  # resolved value instead of three separately-maintained literals.
  redis_key_prefix_value = coalesce(var.redis_key_prefix, "bull")

  # Empty when var.aws_partner_attribution_tag is "", so opting out removes the
  # tag rather than leaving it with an empty value.
  aws_partner_attribution_tags = {
    for k, v in { "aws-apn-id" = var.aws_partner_attribution_tag } : k => v if v != ""
  }

  common_tags = merge(
    {
      ManagedBy = "terraform"
      Project   = "n8n"
    },
    # aws-apn-id is reserved for aws_partner_attribution_tag, so a tags entry
    # cannot override it or bring it back after the input is set to "".
    { for k, v in var.tags : k => v if k != "aws-apn-id" },
    local.aws_partner_attribution_tags,
  )

  # cluster_name + last 6 digits of the account ID keeps names unique across
  # both clusters in the same account and accounts with the same cluster name.
  # Only used to name aws_s3_bucket.n8n when create_s3_bucket = true.
  s3_bucket_name_generated = "n8n-${local.cluster_name}-${substr(data.aws_caller_identity.current.account_id, 6, 6)}"

  # Name of the bucket actually in use: the module-managed bucket when
  # create_s3_bucket = true (the default), or the caller-supplied existing
  # bucket otherwise. n8n.tf and the s3_bucket_name output read this rather
  # than aws_s3_bucket.n8n directly, so both resolve correctly whichever
  # bucket is in play.
  #
  # On the module-managed path this reads the bucket's own name, not
  # s3_bucket_name_generated. aws_s3_bucket.n8n ignores changes to `bucket`
  # (see s3.tf), so the name in state is the one that exists in AWS and can
  # differ from the generated one; pods must be pointed at that bucket. For an
  # existing bucket that is not being replaced, it also stays known at plan
  # time when the account ID read is deferred. aws_kms_key.s3 and its alias do
  # not read this local, so they keep no dependency on the bucket (see s3.tf).
  s3_bucket_name = var.create_s3_bucket ? aws_s3_bucket.n8n[0].bucket : var.existing_s3_bucket_name

  # ARN of the bucket actually in use. aws_iam_policy.s3 (s3.tf) grants access
  # to this ARN regardless of who created the bucket.
  s3_bucket_arn = var.create_s3_bucket ? aws_s3_bucket.n8n[0].arn : "arn:aws:s3:::${var.existing_s3_bucket_name}"

  # KMS key actually protecting the bucket in use, or null when it is not
  # SSE-KMS encrypted. On the caller-supplied bucket path (create_s3_bucket =
  # false) s3_kms_key_arn passes straight through regardless of
  # s3_kms_encryption_enabled, since that toggle only governs a bucket
  # encryption configuration this module never creates there, and an explicit
  # ARN is the only way the pod role can be granted key access to a bucket
  # this module does not create. On the module-managed path, which key
  # protects the bucket is create_s3_kms_key's call, not s3_kms_key_arn's:
  # true means the module's own CMK (aws_kms_key.s3), false means the
  # caller's s3_kms_key_arn is the one actually in use. Either way this
  # resolves to null when s3_kms_encryption_enabled is false, so the IAM
  # grant never names a key that is not actually the bucket's default
  # encryption key.
  s3_kms_key_arn = (
    !var.create_s3_bucket ? var.s3_kms_key_arn :
    var.s3_kms_encryption_enabled ? (var.create_s3_kms_key ? try(aws_kms_key.s3[0].arn, null) : var.s3_kms_key_arn) : null
  )

  # ── n8n multi-main topology ────────────────────────────────────────────────
  # n8n gates multiMain behind the feat:multipleMainInstances license
  # entitlement (Business tier doesn't carry it; Startup/Enterprise do).
  # Enabling it unconditionally makes this module unrunnable on a Business
  # license even at 1 main replica. At or below 1 replica there is nothing to
  # elect a leader among, so multi-main brings no benefit and needs no
  # entitlement; above 1 it is required for correctness, which is also
  # today's default (2). n8n.tf's multiMain.enabled reads this.
  n8n_multi_main_enabled = var.n8n_main_hpa_min_replicas > 1

  # multiMain.enabled being false does not, on its own, stop n8n.tf's main-pod
  # HPA (hpa.main) from scaling main replicas past 1: that HPA reads
  # var.n8n_main_hpa_max_replicas directly, independent of multi-main. Without
  # this clamp, single-main mode (n8n_main_hpa_min_replicas = 1) would still
  # let the HPA scale a second main pod under CPU load, and with
  # multiMain.enabled false that second pod has no leader-election gate to
  # coordinate with the first, so both would independently run every
  # scheduled/cron trigger. n8n.tf's hpa.main.maxReplicas reads this instead
  # of the variable directly, pinning the ceiling to the floor whenever
  # multi-main is disabled, regardless of the variable's own value.
  n8n_main_hpa_effective_max_replicas = local.n8n_multi_main_enabled ? var.n8n_main_hpa_max_replicas : var.n8n_main_hpa_min_replicas

  # Recreate waits for old main pods to stop during upgrades before starting
  # replacements. An HPA ceiling alone cannot prevent RollingUpdate surges.
  # Leave the multi-main chart strategy untouched. Recreate does not prevent
  # overlap following manual pod deletion or node failure.
  # Explicit null clears any previous RollingUpdate settings during upgrade.
  n8n_main_strategy = local.n8n_multi_main_enabled ? {} : { type = "Recreate", rollingUpdate = null }

  # Chart 2.0 (templates/pdb.yaml) renders the main PodDisruptionBudget only
  # when a second main pod can exist (mainReplicas > 1, or hpa.main.enabled
  # with minReplicas > 1); both of those resolve to
  # var.n8n_main_hpa_min_replicas in this module's own wiring, the same
  # condition local.n8n_multi_main_enabled already tests. With a single
  # main the chart renders no PDB object at all now, rather than one with
  # minAvailable = 0: there was never anything to protect, so n8n.tf's pdb
  # block sends the constant minAvailable = 1 unconditionally -- the chart
  # simply ignores it on the single-main path, where it renders nothing.

  # ── Image repository grammar ───────────────────────────────────────────────
  # Shared by the validations on n8n_image_repository and
  # n8n_task_runner_image_repository (variables.tf), so the two cannot drift.
  # A validation may reference a local since Terraform 1.9, and the floor is
  # 1.13. The examples are separate root modules and carry their own copy.
  #
  # Docker's own reference grammar (distribution/reference), narrowed to the
  # repository half: no tag, no digest. Reading it in pieces, since it is one
  # long line by necessity:
  #
  #   label = [A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?
  #   ipv6  = \[[0-9A-Fa-f:]+\]
  #   host  = (label(.label)* | ipv6)(:port)?
  #   sep   = __ | [._] | -+
  #   comp  = [a-z0-9]+(sep[a-z0-9]+)*
  #   ref   = (host/)? comp(/comp)*
  #
  # Every accept and reject in the tests was read off docker's exit code rather
  # than inferred, because two earlier attempts at this validation got the
  # rules backwards in both directions.
  #
  # The host is deliberately permissive about case while path components are
  # not, and that asymmetry is Docker's, not ours. splitDockerDomain treats a
  # first component as a registry host when it contains a dot or a colon, is
  # localhost, *or contains an uppercase letter*, so N8NIO/n8n and MYREG/n8n
  # are pullable while myorg/N8N is not ("repository name must be lowercase")
  # and FOO/BAR is not. Path components may carry doubled separators
  # (my--repo, my__repo, a---b) which an earlier version wrongly rejected.
  #
  # What stays rejected is a reference no registry could serve: a scheme
  # prefix, a second colon, an empty label (a..b, a trailing slash, a doubled
  # slash), a label ending in a hyphen, and an IPv6 zone ID. Each of those
  # otherwise reaches the chart and surfaces as ImagePullBackOff only after
  # the cluster is up, which is the whole point of checking at plan time.
  #
  # The bracketed host is hex and colons only, no dots, which is Docker's
  # grammar exactly: it rejects [....], [a:b.c] and even the IPv4-mapped
  # [::ffff:1.2.3.4], while accepting the structurally meaningless [::::].
  # Matching that is deliberate. Being stricter than docker here would reject
  # an address a registry would have answered on, and this validation has no
  # override.
  #
  # The 255-character limit is not part of this pattern. Docker applies it to
  # the path after normalization, not to the whole string, so each variable
  # checks it in a validation of its own (see n8n_image_repository).
  image_repository_regex = "^(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*|\\[[0-9A-Fa-f:]+\\])(?::[0-9]+)?/)?[a-z0-9]+(?:(?:__|[._]|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:__|[._]|-+)[a-z0-9]+)*)*$"

  # ── n8n service account ────────────────────────────────────────────────────
  # The chart creating its own ServiceAccount is the arrangement we want, with
  # one exception: n8n_image_pull_secrets needs a way to reach the pods, and
  # this module keeps its pre-2.0 workaround for that -- attaching the
  # secrets to the account the pods already run as -- rather than passing
  # through chart 2.0's own top-level imagePullSecrets value; see
  # docs/upgrading-n8n.md. The chart supports the ServiceAccount route too:
  # serviceAccount.create = false with an externally managed name is
  # documented in its own values.yaml, naming Terraform as the example.
  #
  # Chart 2.0, the version this module pins by default (2.0.0), added that
  # top-level imagePullSecrets value (values.yaml), which
  # templates/deployment-{main,worker,webhook-processor}.yaml render directly
  # onto every pod spec, independent of which ServiceAccount is in play
  # (verified against the pulled 2.0.0-rc.1 and 2.0.0 charts). var.n8n_image_pull_secrets
  # could be passed straight through to that value instead, making this
  # whole ServiceAccount take-over unnecessary for this purpose. Left as the
  # pre-2.0 workaround for now (see docs/upgrading-n8n.md); switching is a
  # possible follow-up, not part of this migration.
  #
  # So the module takes the account over, but only when there is something to
  # attach. With the default empty list the chart keeps creating it and nothing
  # about an existing deployment moves.
  n8n_manages_service_account = length(var.n8n_image_pull_secrets) > 0

  # The two owners deliberately use different names, which is not tidiness.
  # helm_release.n8n depends on the ServiceAccount resource, so on the apply
  # that first sets n8n_image_pull_secrets the module creates its account
  # before the upgrade runs. Sharing one name there means creating an object
  # the chart still owns, and the apply stops at "serviceaccounts
  # \"n8n-enterprise\" already exists" with the release untouched. Reversing
  # the dependency does not help either: with create = false the chart drops
  # its account during the upgrade, and the new pods would fail admission
  # looking for a ServiceAccount that Terraform has not created yet.
  #
  # Two names sidestep both. The new account is created alongside the old one,
  # the upgrade points the pods at it and lets Helm delete the chart's, and the
  # same apply works whether or not the deployment already exists.
  #
  # Whichever name is in play has three consumers that must agree: the chart's
  # serviceAccount.name, the Pod Identity association granting S3 access
  # (s3.tf), and the ServiceAccount resource in n8n.tf. Drift between them
  # leaves the pods running as an account with no AWS credentials.
  n8n_service_account_name = local.n8n_manages_service_account ? "n8n-enterprise-pull" : "n8n-enterprise"

  # ── Extra volumes, translated for the chart ────────────────────────────────
  # The inputs are snake_case and typed; the chart wants Kubernetes' camelCase.
  # Doing the translation here rather than asking callers to write chart YAML
  # through a Terraform variable is what makes the inputs checkable at plan
  # time, and keeping it in a local rather than inline in the values map is
  # what makes it assertable: helm_release.n8n.values is unknown at plan time,
  # since it carries the S3 role ARN and the database endpoint among others.
  #
  # default_mode arrives as an octal string and is converted with parseint,
  # because Kubernetes wants the integer. A Terraform number literal cannot do
  # this job: 0644 parses as decimal 644, which is octal 1204.
  n8n_extra_volumes = concat(
    [
      for volume in var.n8n_extra_volumes : merge(
        { name = volume.name },
        volume.config_map == null ? {} : {
          configMap = merge(
            { name = volume.config_map.name },
            volume.config_map.default_mode == null ? {} : {
              defaultMode = parseint(volume.config_map.default_mode, 8)
            },
          )
        },
        volume.secret == null ? {} : {
          secret = merge(
            { secretName = volume.secret.secret_name },
            volume.secret.default_mode == null ? {} : {
              defaultMode = parseint(volume.secret.default_mode, 8)
            },
          )
        },
        volume.persistent_volume_claim == null ? {} : {
          persistentVolumeClaim = merge(
            { claimName = volume.persistent_volume_claim.claim_name },
            volume.persistent_volume_claim.read_only == null ? {} : {
              readOnly = volume.persistent_volume_claim.read_only
            },
          )
        },
      )
    ],
    var.n8n_credentials_overwrite_secret_ref == null ? [] : [
      {
        name = "credentials-overwrite"
        secret = {
          secretName = var.n8n_credentials_overwrite_secret_ref.name
          items = [
            {
              key  = var.n8n_credentials_overwrite_secret_ref.key
              path = var.n8n_credentials_overwrite_secret_ref.key
            },
          ]
        }
      },
    ],
    local.n8n_extra_ca_enabled ? [local.n8n_ca_bundle_volume] : [],
  )

  n8n_extra_volume_mounts = concat(
    [
      for mount in var.n8n_extra_volume_mounts : merge(
        {
          name      = mount.name
          mountPath = mount.mount_path
          readOnly  = mount.read_only
        },
        mount.sub_path == null ? {} : { subPath = mount.sub_path },
      )
    ],
    var.n8n_credentials_overwrite_secret_ref == null ? [] : [
      {
        name      = "credentials-overwrite"
        mountPath = "/etc/n8n/credentials-overwrite"
        readOnly  = true
      },
    ],
    local.n8n_extra_ca_enabled ? [local.n8n_ca_bundle_mount] : [],
  )

  n8n_credentials_overwrite_env = var.n8n_credentials_overwrite_secret_ref == null ? {} : {
    CREDENTIALS_OVERWRITE_DATA_FILE = "/etc/n8n/credentials-overwrite/${var.n8n_credentials_overwrite_secret_ref.key}"
  }

  # ── Extra CA bundle (n8n_extra_ca_pem) ─────────────────────────────────────
  # Node reads one NODE_EXTRA_CA_CERTS file. The PEM lives in a module-managed
  # Secret (public certificates only; the variable rejects private keys) that is
  # mounted read-only at one fixed path on every n8n role. This module sets no
  # NODE_EXTRA_CA_CERTS of its own otherwise (ElastiCache and RDS chains are
  # public or delivered through the chart's own CA values), so there is nothing
  # to merge into the bundle.
  n8n_extra_ca_enabled = var.n8n_extra_ca_pem != null
  n8n_ca_bundle_pem    = local.n8n_extra_ca_enabled ? "${trimspace(var.n8n_extra_ca_pem)}\n" : null

  n8n_ca_bundle_volume = local.n8n_extra_ca_enabled ? {
    name = "ca-bundle"
    secret = {
      secretName = local.n8n_ca_bundle_secret_name
      items      = [{ key = "ca.crt", path = "ca.crt" }]
    }
  } : null

  n8n_ca_bundle_mount = local.n8n_extra_ca_enabled ? {
    name      = "ca-bundle"
    mountPath = "/etc/n8n-certs/ca-bundle.crt"
    subPath   = "ca.crt"
    readOnly  = true
  } : null

  n8n_ca_bundle_env = local.n8n_extra_ca_enabled ? {
    NODE_EXTRA_CA_CERTS = "/etc/n8n-certs/ca-bundle.crt"
  } : {}

  # ── PostgreSQL SSL (DB_POSTGRESDB_SSL_ENABLED/_REJECT_UNAUTHORIZED) ─────────
  # Extracted to its own local, like n8n_credentials_overwrite_env above, so it
  # can be asserted on directly in tests/defaults.tftest.hcl under command =
  # plan: helm_release.n8n's values are unknown at plan time (see AGENTS.md's
  # known mock-provider limitations), so a map built inline inside that
  # resource's env.shared could not be.
  #
  # Set here rather than through the chart's database.ssl.* values, except for
  # the one case below. The module sends the chart's database.ssl.* values
  # only to deliver a CA bundle (local.postgres_ssl_ca_values), so outside
  # that case DB_POSTGRESDB_SSL_ENABLED has to come from env.shared.
  # DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED stays here too, which is why
  # local.postgres_ssl_ca_values below pins the chart's rejectUnauthorized to
  # true: the chart then never computes that name itself.
  #
  # The exception: every pinned chart is 2.x (n8n_chart_version requires
  # major 2 or higher), which renders database.ssl.enabled as
  # DB_POSTGRESDB_SSL_ENABLED itself, and the module sends database.ssl.*
  # only while postgres_ssl_ca_active. In that one case, setting the
  # module's own entry in env.shared alongside it would fail the Helm render
  # outright (chart 2.0's n8n.validateEnv rejects a name the chart already
  # computes), not merely render a harmless duplicate the way a 1.x chart's
  # Kubernetes env list did; the module omits its own entry there for
  # exactly that reason. With no CA or with SSL off, the module's entry
  # stays.
  n8n_postgres_ssl_env = var.db_postgresdb_ssl_enabled ? merge(
    local.postgres_ssl_ca_active ? {} : {
      DB_POSTGRESDB_SSL_ENABLED = "true"
    },
    {
      DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED = tostring(var.db_postgresdb_ssl_reject_unauthorized)
    },
    ) : {
    DB_POSTGRESDB_SSL_ENABLED = "false"
  }

  # ── PostgreSQL SSL CA bundle (chart database.ssl.ca) ───────────────────────
  # The CA bundle reaches n8n through the chart's own database.ssl.ca value,
  # merged into the database values in n8n.tf. Every chart 2.x this module
  # accepts renders it into its ConfigMap as DB_POSTGRESDB_SSL_CA, only inside `if database.ssl.enabled`,
  # and n8n passes that string to the TLS socket as PEM content. Keeping the
  # CA inside the Helm release means a Helm rollback of a failed upgrade
  # (automatic with n8n_helm_atomic = true) restores the previous CA together
  # with the pods, removing the CA is a
  # Helm-only change with no separate object to delete first, and the chart's
  # checksum/config annotation rolls the pods when only the CA changes.
  #
  # rejectUnauthorized is always true here, whatever
  # db_postgresdb_ssl_reject_unauthorized says: the chart renders
  # DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED only when it is false, and
  # local.n8n_postgres_ssl_env above owns that name.
  #
  # Gated on db_postgresdb_ssl_enabled, not only on the CA being set: any
  # non-empty CA makes n8n build a TLS options object, which would turn TLS on
  # for a connection the caller declared plaintext. NOT also gated on
  # db_postgresdb_ssl_reject_unauthorized: while SSL is on the module always
  # sets that variable explicitly, so a CA with verification off is encrypted
  # but unverified, exactly as without it.
  # check.db_postgresdb_ssl_ca_pem_requires_verification (database.tf) flags
  # both combinations as likely a mistake.
  #
  # trimspace keeps the rendered value stable when the caller's PEM file ends
  # in a newline, so whitespace-only edits do not roll the pods. The size
  # validation on db_postgresdb_ssl_ca_pem measures the same trimmed value.
  #
  # The ssl key is omitted entirely when the CA is not delivered, so a
  # deployment without a CA renders byte-identical Helm values to before.
  postgres_ssl_ca_active = var.db_postgresdb_ssl_enabled && var.db_postgresdb_ssl_ca_pem != null
  postgres_ssl_ca_values = local.postgres_ssl_ca_active ? {
    ssl = {
      enabled            = true
      rejectUnauthorized = true
      ca                 = trimspace(var.db_postgresdb_ssl_ca_pem)
    }
  } : {}

  # ── n8n_extra_env collision guard ──────────────────────────────────────────
  # env.shared (n8n.tf's local.n8n_env_shared) merges var.n8n_extra_env in
  # LAST, and merge() resolves a duplicate key last-wins, so any name a caller
  # passes via var.n8n_extra_env would override the value the module set for
  # it in that same merge() -- a silent override chart 2.0 cannot see, since
  # by the time env.shared reaches the chart it is one Terraform-resolved map
  # with no trace of the collision. For a name the CHART itself computes from
  # its own values instead (N8N_PORT, DB_*, QUEUE_*, ...), chart 2.0 catches
  # the collision on its own and fails the Helm render (n8n.validateEnv); this
  # guard exists so that failure surfaces at `terraform plan` instead, with a
  # message naming the dedicated module input to use. These two lists are the
  # reserved surface the escape hatch must not touch: connection, identity,
  # storage, license, and topology vars whose override would silently break or
  # hijack the deployment.
  #
  # Exact names: set by the module in env.shared / the n8n secret, plus the
  # chart-rendered identity/topology/storage/license vars not covered by a
  # prefix below. Keep in sync with local.n8n_env_shared in n8n.tf and the
  # chart values the module sets (database/redis/s3/multiMain/license/
  # secretRefs/webhook/editor).
  #
  # Each exact name carries a tag saying what else would catch a caller
  # setting it, measured against chart 2.0.0 by setting the name in env.shared
  # on top of the module's default values and running `helm template`:
  #   [chart]  chart 2.0.0's n8n.validateEnv also rejects it, because the
  #            chart computes the name itself. This guard moves the failure
  #            from apply to plan and names the module input to use.
  #   [module] the chart accepts it. Either the module writes it into
  #            env.shared itself, so merge() would let the caller's value win
  #            with no error anywhere, or (N8N_WORKER_POOL_NAME) it sets a
  #            topology the module builds elsewhere. This guard is the only
  #            protection.
  # Re-run that check on every chart bump: a [chart] name the chart stops
  # computing becomes [module] if the module writes it, or a candidate for
  # removal if nothing does. The conditional names after the list are all
  # [module]: the chart never computes them (N8N_CONCURRENCY_PRODUCTION_LIMIT
  # is [chart] only in the n8n_worker_concurrency case described there).
  n8n_managed_env_names_base = concat([
    # Set by the module in env.shared or the n8n secret.
    "N8N_ENCRYPTION_KEY",                     # [chart]
    "N8N_LOG_LEVEL",                          # [module]
    "N8N_LOG_OUTPUT",                         # [module]
    "N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS",  # [module]
    "N8N_METRICS",                            # [module]
    "N8N_REINSTALL_MISSING_PACKAGES",         # [module]
    "N8N_COMMUNITY_PACKAGES_PREVENT_LOADING", # [module]
    "N8N_COMMUNITY_PACKAGES_REGISTRY",        # [module]
    "N8N_CUSTOM_EXTENSIONS",                  # [module]
    # Owned by redis_key_prefix, which is the single source of truth for the
    # Redis namespace: it sets this, the chart's redis.prefix (QUEUE_BULL_PREFIX)
    # and the KEDA ScaledObject's listName together. QUEUE_BULL_PREFIX is
    # already covered by the QUEUE_ prefix below; without this entry the two
    # halves could be set independently, leaving n8n's pub/sub channel and
    # Bull's job keys under different namespaces, and KEDA watching a list
    # nothing writes to.
    "N8N_REDIS_KEY_PREFIX", # [module]
    # Owned by the four "n8n defaults that n8n 3.0 changed" inputs. Listed
    # even though each is only emitted when set: an env.shared override would
    # move a limit the module deliberately leaves to n8n without the input
    # saying so. N8N_RUNNERS_TASK_TIMEOUT is already covered by the N8N_RUNNERS_ prefix
    # below and is not repeated here.
    "N8N_UNVERIFIED_PACKAGES_ENABLED",                  # [module]
    "N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES", # [module]
    "N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES",             # [module]
    # WEBHOOK_URL is deliberately absent: it is in n8n_deprecated_env_names.
    # N8N_WEBHOOK_URL is chart-owned (webhook.url, n8n.tf) and would fail the
    # render if set here regardless, but is kept in this list for the same
    # plan-time-over-apply-time reason as every other chart-owned entry below.
    "N8N_WEBHOOK_URL",                    # [chart]
    "N8N_TEMPLATES_ENABLED",              # [module]
    "N8N_PERSONALIZATION_ENABLED",        # [module]
    "N8N_OTEL_ENABLED",                   # [module]
    "N8N_OTEL_EXPORTER_OTLP_ENDPOINT",    # [module]
    "N8N_OTEL_EXPORTER_OTLP_HEADERS",     # [module]
    "N8N_OTEL_EXPORTER_SERVICE_NAME",     # [module]
    "N8N_OTEL_TRACES_SAMPLE_RATE",        # [module]
    "N8N_OTEL_TRACES_INCLUDE_NODE_SPANS", # [module]
    "N8N_OTEL_TRACES_INJECT_OUTBOUND",    # [module]
    "N8N_OTEL_TRACES_PRODUCTION_ONLY",    # [module]
    "N8N_LOG_STREAMING_MANAGED_BY_ENV",   # [module]
    "N8N_LOG_STREAMING_DESTINATIONS",     # [module]
    # Owned by var.n8n_execution_data_storage_mode. Listed even though the module
    # only emits it in "s3" mode: an env.shared override would flip execution
    # data onto S3 (or off it) without the input saying so, and in s3 mode
    # without a licensed n8n every pod refuses to start.
    "N8N_EXECUTION_DATA_STORAGE_MODE", # [module]
    # Owned by the module's executions.data block (n8n.tf). The chart renders
    # all four of its keys unconditionally, so an env.shared duplicate would
    # either fail the chart's own render (chart 2.0) or, on an older chart
    # that still renders these as a plain Kubernetes env list, produce a
    # container env entry listed twice under the same name whose
    # strategic-merge-patch resolution is ambiguous about which occurrence a
    # later change lands on. Observed live 2026-08-24 on such a chart: main
    # and worker pods kept reporting "none" for EXECUTIONS_DATA_SAVE_ON_SUCCESS
    # five minutes after the Helm release's own manifest said "all" in both
    # positions. All four are owned by dedicated inputs
    # (n8n_executions_data_save_on_success / _on_error / _on_progress /
    # _manual_executions), so every guarded name here has a supported knob and
    # none needs the env.shared path.
    "EXECUTIONS_DATA_SAVE_ON_SUCCESS",        # [chart]
    "EXECUTIONS_DATA_SAVE_ON_ERROR",          # [chart]
    "EXECUTIONS_DATA_SAVE_ON_PROGRESS",       # [chart]
    "EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS", # [chart]
    # Computed by chart 2.0 from the module's executions.timeout,
    # executions.timeoutMax and executions.pruning values (n8n.tf;
    # templates/_env.tpl), so n8n.validateEnv fails the render on an
    # env.shared/env.worker duplicate. The chart only skips EXECUTIONS_TIMEOUT
    # while the timeout is -1, but each name here has a dedicated input or a
    # module-fixed value, so all are reserved unconditionally, the same as the
    # four EXECUTIONS_DATA_SAVE_* names above:
    #   - EXECUTIONS_TIMEOUT / _MAX: n8n_execution_timeout / _max.
    #   - EXECUTIONS_DATA_MAX_AGE / _PRUNE_MAX_COUNT: n8n_pruning_max_age /
    #     n8n_pruning_max_count.
    #   - EXECUTIONS_DATA_PRUNE: n8n_pruning_enabled.
    #   - EXECUTIONS_DATA_HARD_DELETE_BUFFER and
    #     EXECUTIONS_DATA_PRUNE_{HARD,SOFT}_DELETE_INTERVAL: fixed by the
    #     module (1 h buffer, 15 min / 60 min intervals; local.n8n_pruning_values).
    # On chart 1.x the same names in config.extraEnv rendered as a second
    # container env entry that Kubernetes resolved last-wins, so a caller
    # could override them; chart 2.0 has no such path through env.shared.
    "EXECUTIONS_TIMEOUT",                         # [chart]
    "EXECUTIONS_TIMEOUT_MAX",                     # [chart]
    "EXECUTIONS_DATA_PRUNE",                      # [chart]
    "EXECUTIONS_DATA_MAX_AGE",                    # [chart]
    "EXECUTIONS_DATA_PRUNE_MAX_COUNT",            # [chart]
    "EXECUTIONS_DATA_HARD_DELETE_BUFFER",         # [chart]
    "EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL", # [chart]
    "EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL", # [chart]
    # Computed by chart 2.0 on every n8n container from
    # config.deploymentArtifact (default "helm-chart/<chart version>"), which
    # this module does not set. Tells n8n's telemetry which artefact installed
    # it; an env.shared duplicate fails the render.
    "N8N_DEPLOYMENT_ARTIFACT", # [chart]
    # Rendered by the chart from module values (identity, topology, storage,
    # license). DB_*, QUEUE_*, N8N_RUNNERS_*, N8N_EXTERNAL_STORAGE_S3_*,
    # N8N_MULTI_MAIN_*, and AWS_* are covered by n8n_managed_env_prefixes.
    "EXECUTIONS_MODE",              # [chart]
    "N8N_DEFAULT_BINARY_DATA_MODE", # [chart]
    "N8N_LICENSE_ACTIVATION_KEY",   # [chart]
    # Owned by var.n8n_worker_pools. N8N_WORKER_POOLS_ENABLED is emitted only
    # when pools are declared, and N8N_WORKER_POOL_NAME is set per worker group
    # by the chart. Reached through env.shared (all pods), an override here
    # would either turn the feature on with no pool to route to, or put every
    # worker, main and webhook pod into one pool at once, which is not a
    # topology the feature has.
    #
    # This list also gates n8n_worker_extra_env, which reaches workers alone, so
    # a pool name there is not the same mistake. It is still refused: pool
    # membership comes with a queue and a KEDA scaler that n8n_worker_pools
    # builds together, and pinning the chart's own worker deployment to a pool
    # through the escape hatch would leave those workers on a pool queue nothing
    # scales. See worker-pools.tf.
    "N8N_WORKER_POOLS_ENABLED",                # [module]
    "N8N_WORKER_POOL_NAME",                    # [module]
    "N8N_LICENSE_DETACH_FLOATING_ON_SHUTDOWN", # [module]
    # N8N_HOST and N8N_PROTOCOL are deliberately absent, unlike chart 1.x:
    # kubernetes_secret.n8n (n8n.tf) still carries both for rollback to a
    # chart 1.x release, but chart 2.0 never reads them from it or from
    # anywhere else, so no n8n container receives them from the module or
    # the chart. n8n itself only falls back to
    # them when N8N_WEBHOOK_URL and N8N_EDITOR_BASE_URL are both unset, which
    # they never are here (webhook.url/editor.url are always set). Both names
    # are free for a caller to use through n8n_extra_env.
    #
    # N8N_PORT stays reserved: the chart now sets it on every n8n process
    # (service.port, n8n.tf's secretRefs-adjacent `service` block), so an
    # env.shared override of it fails the chart's own render regardless.
    "N8N_PORT", # [chart]
    # Chart-owned since chart 2.0 (editor.url / webhook.url, n8n.tf), not a
    # literal env.shared entry the module writes itself as it was pre-2.0.
    "N8N_EDITOR_BASE_URL",                  # [chart]
    "N8N_PROXY_HOPS",                       # [module]
    "N8N_DISABLE_PRODUCTION_MAIN_PROCESS",  # [chart]
    "TZ",                                   # [chart]
    "N8N_DISABLED_MODULES",                 # [module]
    "N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL", # [module]
    # Chart-rendered from redis.worker.timeout (values.yaml). Unlike the
    # three QUEUE_WORKER_* names above it, whose ConfigMap entries only
    # appear when their own redis.worker.* value is set, this key's entry
    # (templates/configmap.yaml, gated only on queueMode.enabled, which this
    # module always sets) has no per-setting guard and always renders. Chart
    # 2.0 fails the render outright if env.shared or env.worker also sets it
    # (n8n.validateEnv); this guard just moves that failure to plan time, with
    # a message pointing at var.n8n_graceful_shutdown_timeout, the supported
    # way to change this value.
    "N8N_GRACEFUL_SHUTDOWN_TIMEOUT", # [chart]
    ],
    # NODE_OPTIONS is reserved ONLY while n8n_node_max_old_space_size_mb is
    # set, unlike every entry above. The distinction matters because it is a
    # whole flag STRING rather than a single setting, and the chart never
    # computes it itself: there is nothing for n8n.validateEnv to catch, so
    # this guard is the only protection. When the module emits it, a caller
    # entry would replace the module's --max-old-space-size wholesale rather
    # than adding to it (this merge() resolves a duplicate key last-wins),
    # silently unpinning the ceiling the input says is in force. When the
    # input is null the module emits nothing, there is no value to clobber,
    # and a caller passing NODE_OPTIONS for unrelated flags
    # (--enable-source-maps, --inspect, their own heap flag) is doing something
    # legitimate that this module has no business rejecting. Reserving it
    # unconditionally would break those callers at plan time on upgrade, for a
    # collision that cannot occur.
    var.n8n_node_max_old_space_size_mb != null ? ["NODE_OPTIONS"] : [],
    # NODE_EXTRA_CA_CERTS is reserved only while n8n_extra_ca_pem is set, for
    # the same reason as NODE_OPTIONS: the module then points it at the mounted
    # bundle, and a caller entry would replace that path wholesale.
    var.n8n_extra_ca_pem != null ? ["NODE_EXTRA_CA_CERTS"] : [],
    # N8N_LICENSE_CERT is reserved ONLY while n8n_license_cert_secret_ref is
    # set, same reasoning as NODE_OPTIONS above: local.n8n_license_cert_env
    # is [] when the input is null, so there is no module-rendered value for
    # a caller entry to clobber, and before this name existed a caller could
    # already pass N8N_LICENSE_CERT through n8n_extra_env or
    # n8n_worker_extra_env. Reserving it unconditionally would reject that
    # existing usage at plan time on upgrade for a collision that cannot
    # occur on the default (null) path.
    local.n8n_license_uses_cert ? ["N8N_LICENSE_CERT"] : [],
    # N8N_CONCURRENCY_PRODUCTION_LIMIT is reserved ONLY while the chart would
    # see a clash, the same conditional pattern as NODE_OPTIONS above. Two
    # cases here (a third, a pool's own concurrency, is checked separately
    # below -- see n8n_managed_env_names): (1) n8n_execution_concurrency_limit
    # != -1, where the module sets the name itself in env.worker
    # (local.n8n_env_worker in n8n.tf; chart 2.0.0 removed
    # executions.concurrency.productionLimit), so a caller entry would either
    # be shadowed on workers or give mains a different value; and (2) n8n_worker_concurrency
    # set, where the chart fails the render whenever queueMode.workerConcurrency
    # and a caller-supplied N8N_CONCURRENCY_PRODUCTION_LIMIT are both present
    # (_helpers.tpl's worker-concurrency validation walks n8n.userEnv, not
    # just n8n.chartEnv). Either way a caller reaching the name through
    # n8n_extra_env or n8n_worker_extra_env would otherwise hit that chart
    # failure at apply time instead of here at plan time. With both at their
    # defaults (-1 and null) nothing collides, so the name stays usable.
    (var.n8n_worker_concurrency != null || var.n8n_execution_concurrency_limit != -1) ? ["N8N_CONCURRENCY_PRODUCTION_LIMIT"] : [],
  )

  # n8n_worker_pools's own extra_env validation (variables.tf) reads
  # n8n_managed_env_names_base above, not this list: that validation lives on
  # var.n8n_worker_pools itself, and this list's third disjunct below reads
  # var.n8n_worker_pools, so referencing this list there would be a validation
  # cycle (Terraform rejects a variable's validation depending on a local that
  # depends on that same variable). The pool-sets-its-own-concurrency case is
  # instead checked directly on var.n8n_worker_pools, reading the variable
  # itself with no local in between; see that variable's validation blocks.
  #
  # n8n_extra_env and n8n_worker_extra_env have no such cycle (their own
  # validations do not feed back into n8n_worker_pools), so they read this
  # full list, adding the third disjunct: any n8n_worker_pools entry setting
  # its own concurrency renders that pool's
  # queueMode.workerGroups[].concurrency, which trips the same
  # n8n.userEnv-wide worker-concurrency validation as n8n_worker_concurrency
  # above, so N8N_CONCURRENCY_PRODUCTION_LIMIT must stay reserved there too.
  n8n_managed_env_names = concat(
    local.n8n_managed_env_names_base,
    anytrue([for p in var.n8n_worker_pools : p.concurrency != null]) ? ["N8N_CONCURRENCY_PRODUCTION_LIMIT"] : [],
  )

  # Env vars n8n has deprecated and logs a warning for on every start, even
  # though it otherwise ignores them. The module does not set these on a
  # current image (WEBHOOK_URL has one exception, below), and the
  # n8n_extra_env/n8n_worker_extra_env/pool extra_env inputs reject them so a
  # caller cannot bring the warning back either.
  n8n_deprecated_env_names = [
    "N8N_AVAILABLE_BINARY_DATA_MODES",
    # Retired with chart 2.0.0 and n8n 3.0. n8n 3.0 always runs manual
    # executions on workers in queue mode and logs a warning while
    # OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS is set; it no longer reads
    # N8N_NATIVE_PYTHON_RUNNER (the runner image decides). Both were reserved
    # as chart-computed names before, so rejecting them here is not new.
    "OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS",
    "N8N_NATIVE_PYTHON_RUNNER",
    # AWS-only so far. Superseded by N8N_WEBHOOK_URL in n8n 2.30.0. The
    # exception: n8n.tf still emits it when the image is not
    # known to be 2.30.0 or newer (local.n8n_needs_legacy_webhook_url_env),
    # since an older image cannot read the successor.
    "WEBHOOK_URL",
  ]

  # Whole env-var families the module/chart owns, matched by prefix so the guard
  # stays correct when the chart adds new members. Each family is mixed in the
  # [chart]/[module] sense above: chart 2.0.0 rejects the names it computes
  # (DB_POSTGRESDB_HOST, QUEUE_BULL_REDIS_HOST, N8N_RUNNERS_MODE,
  # N8N_EXTERNAL_STORAGE_S3_*, N8N_MULTI_MAIN_SETUP_ENABLED) but accepts the
  # ones the module writes itself (DB_POSTGRESDB_POOL_SIZE,
  # QUEUE_BULL_REDIS_KEEP_ALIVE, N8N_RUNNERS_TASK_TIMEOUT), which only this
  # guard protects. This intentionally fails
  # closed: it also blocks DB_*/QUEUE_* *tuning* vars the module does not set
  # today (e.g. DB_LOGGING_ENABLED). If a caller has a genuine need for one, add
  # an exact-match carve-out rather than narrowing the prefix.
  n8n_managed_env_prefixes = [
    "DB_",
    "QUEUE_",
    "N8N_RUNNERS_",
    "N8N_EXTERNAL_STORAGE_S3_",
    "N8N_MULTI_MAIN_",
    "AWS_",
  ]

  # Modules explicitly disabled via N8N_DISABLED_MODULES. A list rather than a
  # direct string assignment so a later toggle for another module can append
  # to it without touching the join() that renders it. See
  # var.n8n_external_secrets_enabled.
  n8n_disabled_modules = concat(
    var.n8n_external_secrets_enabled ? [] : ["external-secrets"],
  )

  # The chart's redis.worker.* block, assembled once from four independent
  # variables. Built here rather than inline in n8n.tf because the
  # surrounding merge() in that file is SHALLOW: separate `{ worker = {...} }`
  # entries would silently overwrite one another and only the last would
  # survive, so setting lock duration and stalled interval together would
  # quietly drop one of them. Assembling the inner map first is what makes
  # them composable.
  #
  # All four values are passed through as plain integers. The chart's
  # values.schema.json types every one of them as `{"type": "integer"}` with
  # a `minimum`, 1000 for the three QUEUE_WORKER_* settings and 1 for
  # timeout, so a quoted string is rejected outright ("got string, want
  # integer") and so is any value below that floor. The matching validations
  # on the variables exist to surface that as a plan-time error rather than a
  # Helm schema failure at apply.
  #
  # Unlike the other three, timeout has no per-setting `{{- if }}` guard in
  # the chart: templates/configmap.yaml renders N8N_GRACEFUL_SHUTDOWN_TIMEOUT
  # unconditionally, so omitting this key when n8n_graceful_shutdown_timeout
  # is null does not disable anything, Helm just falls back to the chart's
  # own values.yaml default (30s) for redis.worker.timeout, identical to
  # today's rendered output.
  n8n_queue_worker_settings = merge(
    var.n8n_queue_worker_lock_duration != null ? {
      lockDuration = var.n8n_queue_worker_lock_duration
    } : {},
    var.n8n_queue_worker_lock_renew_time != null ? {
      lockRenewTime = var.n8n_queue_worker_lock_renew_time
    } : {},
    var.n8n_queue_worker_stalled_interval != null ? {
      stalledInterval = var.n8n_queue_worker_stalled_interval
    } : {},
    var.n8n_graceful_shutdown_timeout != null ? {
      timeout = var.n8n_graceful_shutdown_timeout
    } : {},
  )

  # The chart's values.yaml default for redis.worker.timeout, in seconds, as of
  # the pinned n8n_chart_version (2.0.0). Used only by n8n.tf's
  # graceful_shutdown_fits_grace_period check, for callers who leave
  # n8n_graceful_shutdown_timeout null. tests/scripts/check-main-chart.sh
  # renders the real chart and fails if its default drifts from 30, so update
  # this value together with that assertion on a chart bump.
  n8n_chart_default_graceful_shutdown_timeout = 30

  # True only when that default is known to be what the pods run: the input is
  # unset and the chart comes from the upstream repository. A custom
  # n8n_chart_repository may carry a different default, so the check stays
  # quiet there rather than warn on a number it cannot verify.
  n8n_graceful_shutdown_default_applies = (
    var.n8n_graceful_shutdown_timeout == null &&
    var.n8n_chart_repository == "oci://ghcr.io/n8n-io/n8n-helm-chart"
  )

  # var.n8n_dns_config with unset keys removed.
  #
  # Necessary because the variable's optional() attributes materialise as null
  # rather than being absent, and the chart renders dnsConfig with a bare
  # `{{- toYaml . }}`. Passing the variable through directly would emit
  # `nameservers: null` / `searches: null` into the pod spec, which the API
  # server rejects (it expects a list, not null) with an error that names the
  # pod rather than the Helm value, so it is slow to trace back to here.
  #
  # `options` is rebuilt element-by-element for the same reason: an option with
  # no value is legal DNS (`options edns0` carries no value) and must render as
  # `{name: edns0}`, not `{name: edns0, value: null}`.
  n8n_dns_config_options = var.n8n_dns_config == null ? [] : [
    for o in coalesce(var.n8n_dns_config.options, []) :
    o.value == null ? { name = o.name } : { name = o.name, value = o.value }
  ]

  n8n_dns_config_stripped = var.n8n_dns_config == null ? {} : {
    for k, v in {
      nameservers = var.n8n_dns_config.nameservers
      searches    = var.n8n_dns_config.searches
      options     = length(local.n8n_dns_config_options) == 0 ? null : local.n8n_dns_config_options
    } : k => v if v != null
  }

  # Collapsed to null when nothing survives the stripping, so a caller passing
  # `n8n_dns_config = {}` (or all-null attributes) omits the dnsConfig key from
  # the Helm values entirely rather than rendering `dnsConfig: {}`, keeping the
  # variable's "null omits the block entirely" promise true for every
  # equivalent-to-unset shape.
  n8n_dns_config = length(local.n8n_dns_config_stripped) == 0 ? null : local.n8n_dns_config_stripped

  # The env.shared entry for N8N_PROXY_HOPS, extracted so
  # tests/defaults.tftest.hcl can assert the rendered entry directly.
  # helm_release.n8n depends on kubernetes_namespace, whose attributes are
  # unknown at plan under the mock provider, so the resource's own values
  # argument can't be asserted there; this local has no such dependency and
  # is known at plan. See n8n.tf's local.n8n_env_shared and the
  # n8n_proxy_hops variable description.
  n8n_proxy_hops_env = { N8N_PROXY_HOPS = tostring(var.n8n_proxy_hops) }
}
