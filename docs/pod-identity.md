# EKS Pod Identity

The module grants AWS permissions to pods through
[EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html).
It does not use IRSA: it creates no OIDC provider and no static IAM keys.

Each IAM role trusts the `pods.eks.amazonaws.com` service principal, and a
Pod Identity association binds the role to one namespace and ServiceAccount.
The `eks-pod-identity-agent` EKS add-on delivers the credentials to pods.

## Associations the module creates

| Component | Namespace | ServiceAccount | Grants |
| --- | --- | --- | --- |
| AWS Load Balancer Controller | `kube-system` | `aws-load-balancer-controller` | Load balancer and security group management |
| Cluster Autoscaler | `kube-system` | `cluster-autoscaler` | Scaling the node group |
| EBS CSI driver | `kube-system` | `ebs-csi-controller-sa` | `AmazonEBSCSIDriverPolicy`, for the default `gp3` StorageClass |
| n8n | `namespace` input (default `n8n`) | `n8n-enterprise`, or `n8n-enterprise-pull` when `n8n_image_pull_secrets` is set | `s3:GetObject`, `PutObject`, `DeleteObject` and `ListBucket` on the n8n bucket |

On a cluster you bring (`create_eks = false`):

- The module does not install the Pod Identity agent. The cluster must
  already run it.
- The Load Balancer Controller and Cluster Autoscaler associations are
  created only when `install_lbc` or `install_cluster_autoscaler` is `true`.
  Set one to `false` when the cluster already runs that controller with its
  own association.

See [customer-managed-infrastructure.md](./customer-managed-infrastructure.md).

## Grant permissions to your own workloads

Use the same pattern for a workload you deploy in the same cluster:

```hcl
resource "aws_iam_role" "my_workload" {
  name = "my-workload-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "my_workload" {
  role       = aws_iam_role.my_workload.name
  policy_arn = aws_iam_policy.my_workload.arn
}

resource "aws_eks_pod_identity_association" "my_workload" {
  cluster_name    = module.n8n.cluster_name
  namespace       = "my-namespace"
  service_account = "my-service-account"
  role_arn        = aws_iam_role.my_workload.arn
}
```

The agent add-on is cluster-wide. You do not need to install it again.

## Troubleshooting

### Pods get no credentials, or calls fail with `AccessDenied` or `NoCredentialProviders`

Check that the association's namespace and ServiceAccount match what the pod
runs as:

```bash
kubectl get pod <pod> -n <namespace> -o jsonpath='{.spec.serviceAccountName}'
```

Check that the agent add-on is `ACTIVE`:

```bash
aws eks describe-addon --cluster-name <cluster> --addon-name eks-pod-identity-agent
```

### A new association has no effect on running pods

Pods fetch Pod Identity credentials at start. Restart them after you create
or change an association:

```bash
kubectl rollout restart deployment/<name> -n <namespace>
```

### `409 ResourceInUseException` on a Pod Identity association

This happens with `create_eks = false` when the cluster's
`aws-load-balancer-controller` or `cluster-autoscaler` ServiceAccount already
has an association. EKS allows one per ServiceAccount. Set
`install_lbc = false` or `install_cluster_autoscaler = false`. The module
then installs no second controller and creates no second association.
