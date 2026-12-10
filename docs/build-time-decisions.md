# Settings that can't change after the first apply

Some settings are fixed when a resource is created. Changing them later
replaces the resource, fails, or cannot be undone. Decide them before the
first `terraform apply`.

Each row applies only when the module creates that resource. For a layer you
bring yourself, the same limits apply to whoever manages it.

| Setting | Input | If you change it later | What to do |
| --- | --- | --- | --- |
| EKS cluster name | `cluster_name` | Replaces the cluster, its nodes and every workload. Also replaces the S3 bucket and renames the RDS instance, which changes its endpoint. | Pick the name before the first apply. To rename, build a second cluster and migrate. |
| EKS cluster subnets | `public_subnets`, `private_subnets` | Adding subnets is an in-place update. Removing a subnet the control plane uses, or moving to another VPC, is not supported in place. | List subnets for the life of the cluster. To change VPC, build a new cluster and migrate. |
| Kubernetes service CIDR | None. AWS assigns `10.100.0.0/16` or `172.20.0.0/16`. | Cannot change on an existing cluster. | Check that neither range overlaps a network your pods must reach. If you need a different range, bring your own cluster with `create_eks = false`. |
| EKS authentication mode | None. Always `API`. | Cannot move back to the `aws-auth` ConfigMap. | Only the identity that runs the first apply gets cluster admin. Add `aws_eks_access_entry` resources for everyone else in your own configuration. |
| EKS secrets encryption | `eks_secrets_encryption_enabled` (default `true`) | Cannot be turned off: the apply fails. Turning it on later may replace the cluster. | Decide before the first apply. For an unencrypted cluster, create a new one under a different `cluster_name`. |
| Node instance type | `node_instance_type` | Replaces the node group. The new group is created before the old one is deleted, so you need EC2 quota and subnet IPs for both. Pods on the old nodes are evicted and running executions can be interrupted. | Size from the [examples](../examples/README.md) before the first apply. Change it later in a low-traffic maintenance window. |
| Node disk size | `node_disk_size` | With `node_launch_template_enabled = true` (the default), a rolling update, one node at a time. With `false`, replaces the node group as for the instance type. | Size the disk before the first apply. For a later change, check EC2 quota and free subnet IPs for the extra nodes. |
| Node launch template | `node_launch_template_enabled` (default `true`) | Turning it on replaces the node group. The new group is created before the old one is deleted, so the account needs EC2 quota and subnet IPs for both, and pods on the old nodes are evicted. Turning it off can leave the template attached unless you force a replacement. | Leave it on. To turn it off, plan with `-replace='<module address>.aws_eks_node_group.n8n[0]'`, review the plan, and apply it in a maintenance window. See [Partner attribution tag](./partner-attribution-tag.md). |
| RDS storage encryption | `db_storage_encrypted`, `create_db_kms_key`, `db_kms_key_arn` | Replaces the instance with a new, empty database. | Decide encryption and the key before the first apply. To change later, copy a snapshot to the new key and restore it with `db_snapshot_identifier`. See [Database](./database.md). |
| RDS subnets | `private_subnets` | Adding subnets is in place. Removing a subnet the instance uses fails the apply. Moving to another VPC needs a snapshot and restore. | Choose private subnets that cover the availability zones the database needs long term. |
| Redis topology | `redis_high_availability_enabled`, `redis_transit_encryption_enabled`, `redis_kms_encryption_enabled` | Turning on the first of these replaces Redis. Queued and running executions are lost. | Decide all three before the first apply. To change later, use a maintenance window. See [Redis](./redis.md). |
| Redis in-transit encryption | `redis_transit_encryption_enabled` | Replaces Redis when it is the first of the three inputs above to be turned on. On an existing replication group it changes in place, in steps. | Turn it on before the first apply if you need it. See [Redis TLS and AUTH](./redis-tls.md). |
| Redis encryption key | `redis_kms_encryption_enabled` | The key of an existing replication group cannot be changed. A new key means a new, empty Redis. | Decide before the first apply. |
| S3 bucket name | Derived from `cluster_name`, or `existing_s3_bucket_name` | A new name is a new, empty bucket. | To move data, create a new bucket, copy the objects, then point `existing_s3_bucket_name` at it with `create_s3_bucket = false`. |
| S3 bucket encryption | `s3_kms_encryption_enabled`, `create_s3_kms_key`, `s3_kms_key_arn` | Changes in place, but only objects written afterwards use the new key. Changing `true` to `false` schedules the module's key for deletion, and objects that still use it become unreadable. | Decide before you load data. Never switch `true` to `false` until every object is re-encrypted. See the [key survival checklist](./destroy-cleanup.md#key-survival-checklist). |
| ALB scheme | `ingress_scheme` | The controller deletes and recreates the load balancer. n8n is unreachable until the new one is up and DNS points at it. | Pick `internet-facing` or `internal` before the first apply. |
| n8n encryption key | `n8n_encryption_key`, `n8n_encryption_key_secret_ref` | Every credential stored in n8n becomes unreadable. | Back up the key straight after the first apply. See [After deployment](./post-deployment.md). Never change it on a deployment that holds data. |

To use infrastructure you already run for any of these layers, see
[Customer-managed infrastructure](./customer-managed-infrastructure.md).
