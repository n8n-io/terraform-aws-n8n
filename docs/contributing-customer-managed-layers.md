# Contributing: customer-managed layers

How to add a layer that callers can bring themselves. For the user guide, see
[Customer-managed infrastructure](./customer-managed-infrastructure.md).

## The shape every layer follows

1. **A boolean toggle that defaults to `true`.** `create_<x>` for something
   the module can own, `install_<x>` for a Helm-installed controller. The
   default keeps existing deployments unchanged.
2. **Reference inputs, required only when the toggle is `false`.** Name a
   reference to something the caller already runs `existing_<x>_name`, not
   `<x>_name`.
3. **A `validation` that fails the plan** when the toggle is `false` and a
   reference is missing.
4. **A `check` that warns** when the toggle is `true` and a reference is set
   anyway. That configuration applies cleanly and ignores what the caller
   asked for.

Gate on the boolean, never on whether a reference is null. A caller can wire
any input from a resource attribute that is unknown until apply, and a
`count` that depends on it fails the plan.

## Adding a layer

1. Add the toggle and the reference inputs to `variables.tf`. Use
   `create_database` as the model.
2. Gate every resource the layer owns with `count`, including its IAM roles,
   security groups and Pod Identity associations, not only the main resource.
3. Check whether a resource also depends on another layer's toggle. The
   controller Pod Identity associations are gated on
   `var.create_eks || var.install_<x>`, because an existing cluster can
   already hold an association for that ServiceAccount, and EKS allows one
   role per ServiceAccount.
4. Add the `validation` and `check` blocks. Copy the ones in `database.tf` or
   `redis.tf`.
5. Expose what the layer creates as an output, so a consumer reads the same
   coordinates whoever owns the resource.
6. Add runs to `tests/defaults.tftest.hcl` for both paths: toggle `false` with
   references (resources skipped), and toggle `false` without them (plan
   rejected).
7. Run `terraform-docs .` and add a row to the table in
   [Customer-managed infrastructure](./customer-managed-infrastructure.md).

## Do not verify the caller's resource with a data source

Do not add a `data` source that reads back a caller's bucket or Redis to check
its security settings. It adds an AWS call at plan time that fails for callers
whose credentials cannot read that resource, such as a cross-account bucket.
Check the caller's inputs against each other instead, and document what the
module expects.
