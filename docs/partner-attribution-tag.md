# AWS partner attribution tag

The module adds the tag `aws-apn-id` to every AWS resource it creates that
supports tags. AWS uses it for AWS Partner Revenue Measurement: it attributes
the spend of the tagged resources to n8n as an AWS Partner.

## What AWS reports

The tag is usage data. AWS reports the usage and spend of the tagged resources
to n8n. It does not report the data stored in them. Check this against your
own data policy before you deploy.

The tag is separate from the licensing data n8n sends to its license server
and from n8n's telemetry. Removing the tag changes neither, and turning off
telemetry does not remove the tag.

## What carries the tag

- Every taggable resource the module creates.
- The ALB, listeners, target groups and security groups that the AWS Load
  Balancer Controller creates, when the module installs it
  (`install_lbc = true`, the default).
- Every EBS volume the EBS CSI driver provisions, when the module installs it
  (`create_ebs_csi = true`, the default).
- The EC2 instances, root volumes and primary network interfaces of the node
  group, through a launch template (`node_launch_template_enabled = true`,
  the default).
- In the examples, the VPC, the NAT gateway and the stand-in Redis, RDS and
  S3 resources, through each example's own `aws_partner_attribution_tag`
  input.

## Remove the tag

```hcl
module "n8n" {
  # ...
  aws_partner_attribution_tag = ""
}
```

Run `terraform apply`. Terraform removes the tag from the resources it
manages, and the Load Balancer Controller removes it from the load balancers
it created within a few minutes.

- An `aws-apn-id` key in `tags` is ignored. It cannot change the value or
  bring the tag back.
- EBS volumes that already exist keep the tag. Only volumes provisioned
  afterwards are affected. Untag existing volumes yourself if you need to.
- Changing the tag creates a new launch template version. EKS rolls it out as
  a managed node group update: it adds new nodes, then drains old ones one at
  a time. The account needs spare EC2 quota and free subnet IPs for the extra
  nodes.

## What the tag does not reach

- The cluster security group that EKS creates (`eks-cluster-sg-*`).
- Secondary network interfaces that the VPC CNI attaches to nodes.
- Route 53 validation and alias records, which cannot be tagged.
- A VPC you created yourself. Tag it yourself if you want it included.
- Node instances, their root volumes and network interfaces in an EKS cluster you bring yourself
  (`create_eks = false`).

## The node launch template

`node_launch_template_enabled` attaches a launch template to the node group so
that instances, root volumes and primary network interfaces carry the module's
tags. Two things follow from it:

- **Changing the toggle replaces the node group.** Terraform creates the new
  group before it deletes the old one, so the account needs EC2 quota and
  subnet IPs for both. EKS drains the old nodes all at once and can terminate
  them after a timeout, so single-replica pods and running executions can be
  interrupted. Do it in a maintenance window. To set it back to `false`, plan
  with `-replace='<module address>.aws_eks_node_group.n8n[0]'`, because the
  provider can otherwise plan an in-place update that leaves the template
  attached.
- **The template encrypts each node's root volume** with the region's default
  EBS key. If that default is a customer managed KMS key, its key policy must
  allow the Auto Scaling service-linked role to use the key and create
  grants. Otherwise the nodes fail to launch and the apply fails. See
  [Required AWS KMS key policy for use with encrypted volumes](https://docs.aws.amazon.com/autoscaling/ec2/userguide/key-policy-requirements-EBS-encryption.html).
