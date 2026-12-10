# Destroy and cleanup

How to tear down a deployment, and what to do when `terraform destroy` gets
stuck.

## Prerequisites

Back up the secrets first:

```bash
terraform output -raw n8n_encryption_key   # Save to a password manager
terraform output -raw db_password           # Save to a password manager
```

With `db_password_write_only = true` there is no `db_password` output. Back
up the password from the source that feeds `db_password_wo`.

Set the shell variables this guide uses:

```bash
CLUSTER=$(terraform output -raw cluster_name)
REGION=$(terraform output -raw aws_region)
NS=$(terraform output -raw namespace)
```

Delete the PersistentVolumeClaims of any workloads you deployed beside n8n.
Their EBS volumes are otherwise left behind.

## Standard destroy

```bash
terraform destroy
```

Most destroys finish in 10 to 15 minutes. Terraform removes resources in this
order:

1. Ingress, which deletes the ALB
2. n8n Helm release
3. Namespace, if the module created it (`create_namespace = true`, the default)
4. KEDA, AWS Load Balancer Controller, Cluster Autoscaler, metrics-server
5. EKS node group and cluster
6. RDS, ElastiCache, S3
7. IAM roles and policies

With `create_kubernetes_resources = false`, the module manages nothing inside
the cluster. Remove the Ingress, n8n and the controllers yourself before
`terraform destroy`. See
[Infrastructure-only mode](./infrastructure-only.md#teardown).

## When deletion protection or data retention is enabled

If you turned on the [production data protections](./database.md#protect-data-from-deletion),
`terraform destroy` stops at them.

These settings take effect from Terraform state. After changing any of them,
run `terraform apply` before `terraform destroy`.

- **`db_deletion_protection = true`:** destroy fails on the database with
  `Cannot delete protected DB Instance`. The database is untouched, but
  Terraform has already deleted the n8n release, the Ingress and its ALB, and
  the Route 53 record by then, so n8n is down. To continue, set
  `db_deletion_protection = false` and apply. A full apply also recreates
  n8n. To change only the flag, add
  `-target='module.n8n.aws_db_instance.n8n[0]'`.
- **`db_skip_final_snapshot = false`:** `db_final_snapshot_identifier` must
  be set and unique in the account and region. If a snapshot with that name
  exists, destroy fails with `DBSnapshotAlreadyExists`.
- **`s3_force_destroy = false`:** destroy fails with `BucketNotEmpty`. Empty
  the bucket, including noncurrent versions if versioning is on, and run
  destroy again.

### Key survival checklist

This applies when the module created the KMS key for the database or the
bucket (`create_db_kms_key = true` or `create_s3_kms_key = true`, the
defaults) and you need the data after the destroy. If you supply your own
keys, skip it.

`terraform destroy` schedules the module's keys for deletion. Snapshots and
objects encrypted with them, including the destroy-time final snapshot, are
unreadable from that moment. Before you destroy:

1. Take a manual snapshot and copy it to a key you keep. Restore from the
   copy later.

   ```bash
   aws rds create-db-snapshot \
     --db-instance-identifier "n8n-postgres-$CLUSTER" \
     --db-snapshot-identifier <snapshot-name>
   aws rds copy-db-snapshot \
     --source-db-snapshot-identifier <snapshot-name> \
     --target-db-snapshot-identifier <copy-name> \
     --kms-key-id <retained-key-arn>
   ```

2. Copy or re-encrypt every S3 object to a key you keep. Setting
   `create_s3_kms_key = false` with `s3_kms_key_arn` only affects objects
   written after the change.
3. Save the `n8n_encryption_key` output. Without it, a restored database
   keeps its workflows but cannot decrypt stored credentials.

## KMS keys after destroy

The module's KMS keys (database, EKS, S3, and Redis when enabled) are
scheduled for deletion with a 7-day window, the AWS minimum. During the
window:

- The key cannot decrypt data.
- It costs about $0.23 per key.
- You can apply the same configuration again. Each apply creates new keys
  and aliases.

To recover a key inside the window, cancel the deletion and enable the key:

```bash
aws kms cancel-key-deletion --key-id <key-id>
aws kms enable-key --key-id <key-id>
```

Then import it into state at its address: `aws_kms_key.db[0]`,
`aws_kms_key.eks[0]`, `aws_kms_key.s3[0]`, or `aws_kms_key.redis[0]`, under
your module's address.

Do not set `s3_kms_encryption_enabled = false` while objects in the bucket
still use the module's key. The change schedules the key for deletion
straight away, and only new objects use the new default. Re-encrypt existing
objects first.

## Troubleshooting

### Ingress deletion hangs

**Symptom:** `terraform destroy` stalls on `kubernetes_ingress_v1.n8n` for several minutes.

**Cause:** The AWS Load Balancer Controller (LBC) pods are unhealthy, and the controller's webhook rejects changes to the Ingress.

**Fix:** Delete the webhook configurations:

```bash
kubectl delete validatingwebhookconfiguration aws-load-balancer-webhook
kubectl delete mutatingwebhookconfiguration aws-load-balancer-webhook
```

Then strip the LBC finalizer from all Ingresses:

```bash
kubectl get ingress -n "$NS" -o name | while read ing; do
  kubectl patch "$ing" -n "$NS" --type=merge \
    -p '{"metadata":{"finalizers":null}}'
done
```

### Ingress deletion hangs on `ResourceInUse` for a target group

**Symptom:** `terraform destroy` fails with `Error: Ingress (n8n/n8n-webhook-public) still exists`
after waiting out the delete timeout. The Ingress has a `deletionTimestamp` but still
holds the `ingress.k8s.aws/resources` finalizer, and LBC logs repeat:

```text
failed to delete targetGroup: ... ResourceInUse: Target group '...' is currently
in use by a listener or a rule
```

**Cause:** AWS can report a target group as in use for several minutes after
its load balancer is deleted. LBC keeps retrying the delete and holds the
finalizer until it succeeds. The Ingress has a 20 minute delete timeout, so
this usually resolves without action.

**Do not strip the finalizer.** That leaves the target group orphaned. Check
for orphans with:

```bash
aws elbv2 describe-target-groups \
  --query "TargetGroups[?length(LoadBalancerArns)==\`0\`].TargetGroupName" --output table
```

**Fix:** Wait for AWS to release the target group, then let LBC finish.

```bash
# 1. Poll until the target group can be deleted.
TG=<target-group-arn-from-the-LBC-error>
until aws elbv2 delete-target-group --target-group-arn "$TG" 2>/dev/null; do
  aws elbv2 describe-target-groups --target-group-arns "$TG" >/dev/null 2>&1 || break
  sleep 30
done

# 2. Restart LBC so it retries now.
kubectl rollout restart deployment/aws-load-balancer-controller -n kube-system
kubectl rollout status  deployment/aws-load-balancer-controller -n kube-system

# 3. The finalizer clears within a minute. Run the destroy again.
terraform destroy
```

### Namespace stuck in Terminating

**Symptom:** The namespace stays in `Terminating` state for more than 2 minutes.

**Cause:** Custom resources (ScaledObjects, TargetGroupBindings) still carry finalizers from controllers that are already uninstalled.

**Fix:** Remove the finalizers from everything left in the namespace:

```bash
kubectl api-resources --verbs=list --namespaced -o name | while read RESOURCE; do
  kubectl get "$RESOURCE" -n "$NS" \
    -o jsonpath='{range .items[?(@.metadata.finalizers)]}{@.kind}/{@.metadata.name}{"\n"}{end}' \
    2>/dev/null | while read OBJ; do
    [ -n "$OBJ" ] || continue
    NAME=$(echo "$OBJ" | cut -d/ -f2)
    kubectl patch "$RESOURCE/$NAME" -n "$NS" --type=merge \
      -p '{"metadata":{"finalizers":null}}'
  done
done
```

### VPC deletion fails with DependencyViolation

**Symptom:** Terraform fails to delete VPC resources (subnets, internet gateway, or the VPC itself) with a `DependencyViolation` error.

**Cause:** Network interfaces or security groups created by LBC or EKS were left behind when the cluster was destroyed.

**Fix:** Delete the orphaned network interfaces:

```bash
VPC_ID="<your-vpc-id>"

# Find available (detached) K8s ENIs
aws ec2 describe-network-interfaces \
  --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" \
            "Name=status,Values=available" \
            "Name=description,Values=aws-K8S-*" \
  --query "NetworkInterfaces[*].NetworkInterfaceId" \
  --output text | tr '\t' '\n' | while read ENI_ID; do
  echo "Deleting ENI $ENI_ID..."
  aws ec2 delete-network-interface --region "$REGION" \
    --network-interface-id "$ENI_ID"
done
```

Then delete the orphaned security groups:

```bash
VPC_ID="<your-vpc-id>"

# Find LBC-created and EKS-managed SGs
for PATTERN in "k8s-*" "eks-cluster-sg-*"; do
  SGS=$(aws ec2 describe-security-groups \
    --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" \
              "Name=group-name,Values=$PATTERN" \
    --query "SecurityGroups[*].GroupId" \
    --output text 2>/dev/null)
  
  for SG_ID in $SGS; do
    echo "Revoking rules on $SG_ID..."
    # Revoke ingress/egress to break cross-references
    aws ec2 revoke-security-group-ingress --region "$REGION" \
      --group-id "$SG_ID" \
      --ip-permissions "$(aws ec2 describe-security-groups \
        --region "$REGION" --group-ids "$SG_ID" \
        --query 'SecurityGroups[0].IpPermissions' --output json)" 2>/dev/null || true
    aws ec2 revoke-security-group-egress --region "$REGION" \
      --group-id "$SG_ID" \
      --ip-permissions "$(aws ec2 describe-security-groups \
        --region "$REGION" --group-ids "$SG_ID" \
        --query 'SecurityGroups[0].IpPermissionsEgress' --output json)" 2>/dev/null || true
  done
  
  for SG_ID in $SGS; do
    echo "Deleting $SG_ID..."
    aws ec2 delete-security-group --region "$REGION" \
      --group-id "$SG_ID" || true
  done
done
```

### VPC destroy sits on "Still destroying" for ~10 minutes

**Symptom:** `terraform destroy` does not fail. It keeps reporting
`module.vpc.aws_vpc.this[0]: Still destroying...` for many minutes. A VPC
normally deletes in seconds.

**Cause:** LBC creates a shared backend security group named
`k8s-traffic-<cluster>-<hash>`. Terraform does not manage it. LBC normally
deletes it with the last Ingress, but it can be left behind when the Ingress
teardown did not finish cleanly. The VPC cannot be deleted while it exists.

**Fix:** Find the security group by tag, which identifies the owning cluster
in a shared VPC, and delete it:

```bash
VPC_ID="<your-vpc-id>"
CLUSTER="<your-cluster-name>"

aws ec2 describe-security-groups \
  --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" \
            "Name=tag:elbv2.k8s.aws/cluster,Values=$CLUSTER" \
            "Name=tag:elbv2.k8s.aws/resource,Values=backend-sg" \
  --query "SecurityGroups[*].{Id:GroupId,Name:GroupName}" --output table

# Confirm it is the cluster you are destroying, then delete it.
aws ec2 delete-security-group --region "$REGION" --group-id "<sg-id>"
```

The running `terraform destroy` picks this up on its next retry.

### Orphaned ALB blocks IGW/VPC deletion

**Symptom:** Deleting the internet gateway or the VPC fails, and the ALB still exists.

**Cause:** LBC was removed before it deleted the ALB.

**Fix:**

```bash
VPC_ID="<your-vpc-id>"

# Find and delete cluster-owned ALBs
ALB_ARNS=$(aws elbv2 describe-load-balancers \
  --region "$REGION" \
  --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerArn" \
  --output text)

for ARN in $ALB_ARNS; do
  OWNED=$(aws elbv2 describe-tags --region "$REGION" \
    --resource-arns "$ARN" \
    --query "TagDescriptions[0].Tags[?Key=='elbv2.k8s.aws/cluster' && Value=='$CLUSTER'].Value" \
    --output text)
  if [ -n "$OWNED" ]; then
    echo "Deleting ALB $ARN..."
    aws elbv2 delete-load-balancer --region "$REGION" \
      --load-balancer-arn "$ARN"
  fi
done

# Wait for ALBs to fully deprovision (ENIs released)
echo "Waiting 60s for ALB deprovisioning..."
sleep 60

# Delete orphaned target groups
TG_ARNS=$(aws elbv2 describe-target-groups \
  --region "$REGION" \
  --query "TargetGroups[?VpcId=='$VPC_ID'].TargetGroupArn" \
  --output text)

for TG_ARN in $TG_ARNS; do
  OWNED=$(aws elbv2 describe-tags --region "$REGION" \
    --resource-arns "$TG_ARN" \
    --query "TagDescriptions[0].Tags[?Key=='elbv2.k8s.aws/cluster' && Value=='$CLUSTER'].Value" \
    --output text)
  if [ -n "$OWNED" ]; then
    echo "Deleting target group $TG_ARN..."
    aws elbv2 delete-target-group --region "$REGION" \
      --target-group-arn "$TG_ARN"
  fi
done
```

### Node group deletion takes 30+ minutes

**Symptom:** `terraform destroy` stalls on `aws_eks_node_group.n8n` for 30 minutes.

**Cause:** EKS adds a `Terminate-LC-Hook` lifecycle hook with a 30 minute timeout to the node group's Auto Scaling group. If the control plane is already gone, nothing answers the hook and each instance waits the full timeout.

**Fix:** Delete the lifecycle hook:

```bash
# Find the ASG name
ASG_NAME=$(aws autoscaling describe-auto-scaling-groups \
  --region "$REGION" \
  --query "AutoScalingGroups[?contains(Tags[?Key=='eks:cluster-name'].Value, '$CLUSTER')].AutoScalingGroupName" \
  --output text)

# Delete the hook
aws autoscaling delete-lifecycle-hook \
  --region "$REGION" \
  --auto-scaling-group-name "$ASG_NAME" \
  --lifecycle-hook-name "Terminate-LC-Hook"

# If instances are already stuck in Terminating:Wait, complete the action
for INSTANCE_ID in $(aws autoscaling describe-auto-scaling-instances \
  --region "$REGION" \
  --query "AutoScalingInstances[?AutoScalingGroupName=='$ASG_NAME' && LifecycleState=='Terminating:Wait'].InstanceId" \
  --output text); do
  aws autoscaling complete-lifecycle-action \
    --region "$REGION" \
    --auto-scaling-group-name "$ASG_NAME" \
    --lifecycle-hook-name "Terminate-LC-Hook" \
    --instance-id "$INSTANCE_ID" \
    --lifecycle-action-result CONTINUE
done
```

### Orphaned EBS volumes

**Symptom:** EBS volumes tagged with the cluster name remain after destroy.

**Cause:** PersistentVolumeClaims from workloads deployed beside n8n were not deleted before the node group was removed.

**Fix:**

```bash
VOL_IDS=$(aws ec2 describe-volumes \
  --region "$REGION" \
  --filters "Name=tag:kubernetes.io/cluster/$CLUSTER,Values=owned" \
  --query "Volumes[*].VolumeId" \
  --output text)

for VOL in $VOL_IDS; do
  echo "Deleting volume $VOL..."
  aws ec2 detach-volume --region "$REGION" --volume-id "$VOL" --force 2>/dev/null || true
  sleep 5
  aws ec2 delete-volume --region "$REGION" --volume-id "$VOL"
done
```

### Removing stuck resources from Terraform state

If a resource was deleted outside Terraform and Terraform cannot refresh it, remove it from state:

```bash
# List all resources in state
terraform state list

# Remove a specific resource from state (does NOT delete the actual resource)
terraform state rm <resource_address>

# Example: remove a namespace that was force-deleted via kubectl
terraform state rm kubernetes_namespace.n8n[0]
```

Then run `terraform destroy` again.
