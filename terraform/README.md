# terraform/

The containers the warehouse lives in: database, schemas, warehouse, roles, grants, the GCS bucket,
the storage integration, the external stage and the tasks.

```
versions.tf      provider versions, credential wiring, the commented GCS backend
main.tf          database, schemas, warehouse, roles, grants, bucket, integration, stage, tasks
variables.tf     every knob, with the defaults that make sense for dev
outputs.tf       names other tooling needs, including the minted GCP service account
envs/dev.tfvars  small, cheap, tasks off
envs/prod.tfvars bigger warehouse, longer retention, tasks on
```

## What this does and does not manage

| Terraform | dbt / the pipeline |
|---|---|
| database, schemas, warehouse | tables, views, the marts |
| roles and grants | model contracts and tests |
| GCS bucket + IAM binding | the data in it |
| storage integration, external stage, file format | `COPY INTO` execution |
| that the tasks exist, their schedule and retry policy | what those tasks run |

**Terraform does not manage a single table**, and that is the design, not an omission. dbt drops and
recreates `ANALYTICS` tables on every build. If Terraform also declared them, every `dbt build`
would produce Terraform drift and every `terraform apply` would threaten to destroy what dbt just
made. Two tools with write authority over the same object is not a division of labour, it is a
race. The line is: Terraform owns the objects that *hold* data, dbt owns the objects that *are*
data.

## Running it

Credentials come from the environment. Nothing sensitive is in any file here.

```bash
export SNOWFLAKE_ORGANIZATION_NAME=<your-org>      # the ORGNAME half of ORGNAME-ACCOUNT
export SNOWFLAKE_ACCOUNT_NAME=<your-account>       # the ACCOUNT half
export SNOWFLAKE_USER=<your-user>
export SNOWFLAKE_AUTHENTICATOR=SNOWFLAKE_JWT
export SNOWFLAKE_PRIVATE_KEY="$(cat ~/.snowflake/keys/snowflake_key.p8)"
export SNOWFLAKE_ROLE=ACCOUNTADMIN

gcloud auth application-default login    # once

terraform init
terraform fmt -recursive -check
terraform validate
terraform plan -var-file=envs/dev.tfvars
```

Note the provider's TOML format is **not** the snow CLI's. The CLI writes
`[connections.default]`; the provider expects `[default]`. Pointing the provider at the CLI's file
fails with `260000: account is empty`. Environment variables sidestep it.

## State

`terraform.tfstate` contains values you would not commit — object metadata, and for some resource
types the secrets themselves. Treat it as sensitive:

- Remote backend, not local. The GCS backend block in `versions.tf` is commented out because the
  state bucket does not exist in this account and enabling it would break `init` for anyone cloning
  this. Uncomment it once the bucket is there.
- GCS backend gives locking for free, so two engineers cannot apply at once.
- Turn on object versioning on the state bucket **before** you need it.
- Encrypt at rest (CMEK if the org requires it) and restrict the bucket to the CI service account
  plus the platform team.
- `*.tfstate` is in the repository's `.gitignore`.

## Adopting the objects that already exist

`SALES_DW` was built by hand across Sections 2–4 and is not managed here — `envs/dev.tfvars` points
at `SALES_DW_TF` precisely so `plan` does not pretend otherwise. Bringing the real objects under
management is `import`, not recreate:

```hcl
import {
  to = snowflake_database.sales
  id = "SALES_DW"
}

import {
  to = snowflake_schema.layers["ANALYTICS"]
  id = "\"SALES_DW\".\"ANALYTICS\""
}

import {
  to = snowflake_warehouse.compute
  id = "COMPUTE_WH"
}

import {
  to = snowflake_task.load_raw
  id = "\"SALES_DW\".\"ANALYTICS\".\"TASK_LOAD_RAW\""
}
```

Then `terraform plan -generate-config-out=generated.tf` to see what the objects actually look like,
reconcile the config until the plan is empty, and only then apply. The order matters: an import
whose config does not match produces a plan full of changes, and applying that is how a live
warehouse gets reshaped by accident.

## Workflow

1. `terraform fmt -recursive` and `terraform validate` on every commit.
2. `terraform plan` on the PR, output posted to the PR. **Plan is the review artifact** — reviewing
   HCL without a plan misses everything the provider computes.
3. `tflint` for provider-specific lint, `checkov` for policy (public buckets, missing encryption,
   over-broad grants).
4. `apply` only from CI, only on merge to main, only after a human approves the plan.
5. **Never `-target`.** It applies a subset and leaves state describing a system that never existed.
   If a targeted apply looks necessary, the configuration is too coupled — split it.
6. Nightly `plan` in CI with a non-empty diff failing the build. That is drift detection: it catches
   the console change someone made at 2am during an incident and forgot to bring back.
