# Customer-managed S3 bucket example

The same deployment as [`small`](../small/README.md), except that n8n stores its files in a bucket the module does not create (`create_s3_bucket = false`). Use it as a reference when the bucket must be one your organization already manages, for example for its lifecycle policy, replication or naming rules.

See [docs/customer-managed-infrastructure.md](../../docs/customer-managed-infrastructure.md) for the inputs.

## What it creates

- A stand-in for your existing bucket, in the "Customer-managed S3 bucket (stand-in)" section of `main.tf`: an S3 bucket with a public-access block and SSE-S3 encryption.
- Everything `small` creates except the bucket. The module grants the n8n pods access to the stand-in through its IAM role and Pod Identity.

The module does not configure public-access blocking or encryption on a bucket you supply. Securing the bucket is your job, which is why the stand-in sets both itself.

## Prerequisites

The same as [`small`](../small/README.md#prerequisites).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set n8n_domain, route53_zone_id and n8n_license_key

terraform init
terraform apply -compact-warnings
```

## Use your own bucket

1. Delete the "Customer-managed S3 bucket (stand-in)" section from `main.tf`. Delete the `data "aws_caller_identity" "current"` block too if nothing else uses it.
2. In `module "n8n"`, set your bucket's name:

   ```hcl
   create_s3_bucket        = false
   existing_s3_bucket_name = "your-existing-bucket-name"
   ```

3. If the bucket is encrypted with your own KMS key, also set `s3_kms_key_arn`. Without it, the n8n pods cannot read or write the bucket.

## After apply and teardown

Follow [After apply](../small/README.md#after-apply) and [Teardown](../small/README.md#teardown) in `small`.

## Production considerations

The database rows in [`small`](../small/README.md#production-considerations) apply. The module still creates RDS here, and this example passes the same `db_*` inputs through.

`s3_force_destroy` does not apply, because the module does not create the bucket. The stand-in bucket has its own `customer_managed_s3_force_destroy` variable.

## Inputs and outputs

The inputs are in [`variables.tf`](./variables.tf) and the outputs in [`outputs.tf`](./outputs.tf). Most inputs pass straight through to the module, and the [module's Inputs table](../../README.md#inputs) describes them in full.
