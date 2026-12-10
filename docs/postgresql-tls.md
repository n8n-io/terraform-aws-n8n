# PostgreSQL TLS certificate verification

The connection between n8n and PostgreSQL is encrypted by default
(`db_postgresdb_ssl_enabled = true`), but n8n does not verify the server's
certificate. To make n8n verify it, turn verification on and supply the CA
bundle to trust.

Verification is off by default because RDS server certificates chain to
Amazon's RDS certificate authority, which Node.js does not trust without the
bundle.

## Turning on verification

1. Download the RDS CA bundle for your region:

   ```text
   https://truststore.pki.rds.amazonaws.com/<region>/<region>-bundle.pem
   ```

   The module does not download it for you. The bundle is public, so you can
   commit it next to your Terraform configuration.

2. Set both inputs and apply:

   ```hcl
   db_postgresdb_ssl_reject_unauthorized = true
   db_postgresdb_ssl_ca_pem              = file("${path.module}/us-east-1-bundle.pem")
   ```

The change rolls the main, worker, and webhook-processor pods. It does not
modify the database. Try it in a non-production environment first: with a
bundle that does not cover the server's certificate, every database
connection fails. See [When a new bundle is wrong](#when-a-new-bundle-is-wrong).

Both inputs apply to the module's RDS instance and to an external `db_host`
(`create_database = false`). For a PostgreSQL server that is not RDS, supply
that server's CA bundle.

### Use the endpoint host name

Verification also checks the server's name. The RDS endpoint always matches
its certificate. A `db_host` set to a custom DNS alias or an IP address does
not, and every connection fails with a host name mismatch. Set `db_host` to
the endpoint name AWS gives you.

### Bundle size limit

The bundle may be at most 131,050 bytes after trimming. The plan checks this.

- A regional bundle is about 5 KB.
- The combined `global-bundle.pem` is about 170 KB and does not fit.
- Windows (CRLF) line endings add one byte per line. Convert to LF if you are
  near the limit.

If n8n connects to databases in more than one region, join only those
regional bundles:

```hcl
db_postgresdb_ssl_ca_pem = join("\n", [
  file("${path.module}/us-east-1-bundle.pem"),
  file("${path.module}/eu-west-1-bundle.pem"),
])
```

## Plan-time warnings

The plan warns about a setting that has no effect. It does not fail.

| You set | What happens |
| --- | --- |
| `db_postgresdb_ssl_reject_unauthorized = true` with `db_postgresdb_ssl_enabled = false` | There is no TLS connection to verify. The setting is ignored. |
| `db_postgresdb_ssl_ca_pem` with `db_postgresdb_ssl_reject_unauthorized = false` | The connection stays encrypted but unverified. n8n does not use the bundle. |
| `db_postgresdb_ssl_ca_pem` with `db_postgresdb_ssl_enabled = false` | The bundle is not passed to n8n. |

## AWS's CA rotation

AWS rotates the RDS certificate authority and retires older ones. A regional
bundle includes every CA generation RDS currently issues from in that region,
so moving your instance to another current generation needs no change.

When AWS adds a CA your instance will use, download the bundle again and
apply it before the instance's certificate rotates. Otherwise verified
connections fail. AWS publishes the schedule, and the
`aws rds describe-certificates` command that shows your instance's CA, in
[Using SSL/TLS to encrypt a connection to a DB instance or cluster](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html).

CA rotation does not affect the default, unverified configuration.

### When a new bundle is wrong

New pods cannot connect to the database, and the apply fails when it reaches
`n8n_helm_timeout` (600 seconds by default).

- With `n8n_helm_atomic = false` (the default), the release stays failed.
  Restore the previous bundle file, or fix the new one, and apply again.
- With `n8n_helm_atomic = true`, Helm rolls the release back to the previous
  bundle. Fix the bundle before the next apply.

Rolling back is safe here, because a CA change does not touch the database.

While the failing upgrade runs:

- Workers stop processing the queue until the release is fixed or rolled
  back.
- Webhook processors keep serving from their old pods. So do main pods in
  the default multi-main topology.
- With a single main (`n8n_main_hpa_min_replicas = 1`), the editor is
  unavailable until the release is fixed or rolled back.

Roll out a new bundle when a queue stall is acceptable, and watch the apply.

## Removing the CA

Set `db_postgresdb_ssl_ca_pem` back to `null` and
`db_postgresdb_ssl_reject_unauthorized` back to `false`. This changes only
the Helm release and rolls the pods.

## PgBouncer topologies (`examples/large`)

These inputs configure only the connection from n8n to `db_host`. In
`examples/large`, `db_host` is an in-cluster PgBouncer and that connection is
plain TCP (`db_postgresdb_ssl_enabled = false`), so they have no effect
there.

The example's PgBouncer connects to Aurora with `SERVER_TLS_SSLMODE=require`:
encrypted, not verified. To verify that connection, change the example's
PgBouncer configuration to `SERVER_TLS_SSLMODE=verify-full` and mount a CA
bundle into the PgBouncer pods.
