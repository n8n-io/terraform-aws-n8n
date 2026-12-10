# Customer-managed cluster example

The same deployment as [`small`](../small/README.md), except that n8n runs on an EKS cluster the module does not create (`create_eks = false`). Use it as a reference when a platform team already runs EKS and n8n should deploy onto a shared cluster.

See [docs/customer-managed-infrastructure.md](../../docs/customer-managed-infrastructure.md) for the inputs.

## What it creates

- A stand-in for your existing cluster, in the "Customer-managed EKS cluster (stand-in)" section of `main.tf`: an EKS cluster, a node group sized like `small` (`t3.xlarge`, 3 to 6 nodes), their IAM roles, and the `eks-pod-identity-agent` add-on.
- Everything `small` creates except the cluster and node group: RDS, Redis, S3, the cluster controllers, the EBS CSI driver and the n8n Helm release.

## What your cluster must provide

The plan fails unless the cluster:

- Has the `eks-pod-identity-agent` add-on installed.
- Is in the VPC you pass as `vpc_id`.

The module cannot check the next four. You confirm them by setting `existing_eks_cluster_prerequisites_confirmed = true`:

1. **Node capacity.** The cluster can schedule the n8n pods at their autoscaling maximums. Check this carefully on clusters that use Karpenter, self-managed node groups or Fargate.
2. **Cluster Autoscaler tags.** The node group carries `k8s.io/cluster-autoscaler/<cluster>=owned` and `k8s.io/cluster-autoscaler/enabled=true`. Or you set `install_cluster_autoscaler = false` because the cluster has its own autoscaler.
3. **API access.** The cluster's API endpoint is reachable from where you run `terraform apply`.
4. **No name collisions.** Nothing on the cluster already uses the IAM role names, ServiceAccount names or Pod Identity associations the module creates.

The stand-in cluster meets all four.

## Prerequisites

The same as [`small`](../small/README.md#prerequisites).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

## Use your own cluster

Do steps 1 to 3 together. `terraform validate` fails if any reference to the stand-in remains.

1. Delete the "Customer-managed EKS cluster (stand-in)" section from `main.tf`, the `customer_managed_node_*` variables, and the stand-in's two entries in the `depends_on` of `module "n8n"`.
2. Delete the `customer_managed_cluster_name` output from `outputs.tf`.
3. In `module "n8n"`, set your cluster's name. Replace `vpc_id`, `vpc_cidr_block`, `private_subnets` and `public_subnets` with your cluster's VPC, because the plan fails if the cluster is in a different VPC. The subnets need the `kubernetes.io/cluster/<cluster name> = shared` tag, plus `kubernetes.io/role/elb` on public subnets and `kubernetes.io/role/internal-elb` on private ones, or the load balancer is never created. If nothing else uses `module "vpc"`, delete it and its `depends_on` entry. Remove the `kubernetes_version` argument and its variable:

   ```hcl
   create_eks                                   = false
   existing_eks_cluster_name                    = "your-existing-cluster-name"
   existing_eks_cluster_prerequisites_confirmed = true # after you have checked the four items above
   ```

4. Leave `providers.tf` as it is. It reads the cluster endpoint from the module's outputs, which now describe your cluster.

With `create_eks = false`, `kubernetes_version` only produces a plan warning when it differs from the cluster's real version.

## AWS Partner Revenue Measurement tag

EKS does not copy a node group's tags to the instances and volumes it launches, so the stand-in's nodes do not carry `aws-apn-id`. The same is true of your own node group unless it has a launch template with `tag_specifications`. Adding a launch template to an existing node group replaces its nodes. See [docs/partner-attribution-tag.md](../../docs/partner-attribution-tag.md).

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`.

## Production considerations

The same as [`small`](../small/README.md#production-considerations). The module still creates RDS and S3 here, and this example passes the same inputs through.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
