# Section 5 — the containers, in Terraform.
#
# The boundary: Terraform owns the objects that hold data, dbt owns the objects
# that *are* data. Nothing here creates a table, a view or a mart — see
# terraform/README.md for why.

locals {
  db = "${var.name_prefix}${var.database_name}"
}

# ── Snowflake: the container ──────────────────────────────────────────────────

resource "snowflake_database" "sales" {
  name                        = local.db
  comment                     = "Sales warehouse. Schemas by layer; contents owned by dbt."
  data_retention_time_in_days = var.database_retention_days
}

# RAW is reloadable from the source files, so it gets the cheap retention;
# ANALYTICS is what the business reports off, so it gets the long window — the
# same 90/1 split Section 2.4 sets on the live database.
resource "snowflake_schema" "layers" {
  for_each = var.schema_retention_days

  database                    = snowflake_database.sales.name
  name                        = each.key
  data_retention_time_in_days = each.value
  with_managed_access         = false
  comment                     = "Layer: ${each.key}"
}

resource "snowflake_warehouse" "compute" {
  name                         = "${var.name_prefix}${var.warehouse_name}"
  warehouse_size               = var.warehouse_size
  auto_suspend                 = var.warehouse_auto_suspend
  auto_resume                  = "true"
  min_cluster_count            = var.warehouse_min_clusters
  max_cluster_count            = var.warehouse_max_clusters
  initially_suspended          = true
  statement_timeout_in_seconds = 3600
  comment                      = "Transformation + task execution."
}

# ── Snowflake: roles and grants ───────────────────────────────────────────────
# Two roles, because two things use this warehouse: the pipeline writes, analysts
# read. Splitting them makes "the pipeline can drop ANALYTICS but a BI tool
# cannot" true by construction rather than by convention.

resource "snowflake_account_role" "transformer" {
  name    = "${var.name_prefix}TRANSFORMER"
  comment = "Owns the transformation. Used by dbt and by the tasks."
}

resource "snowflake_account_role" "analyst" {
  name    = "${var.name_prefix}ANALYST"
  comment = "Read-only on ANALYTICS."
}

resource "snowflake_grant_privileges_to_account_role" "transformer_db" {
  account_role_name = snowflake_account_role.transformer.name
  privileges        = ["USAGE", "CREATE SCHEMA"]

  on_account_object {
    object_type = "DATABASE"
    object_name = snowflake_database.sales.name
  }
}

resource "snowflake_grant_privileges_to_account_role" "transformer_wh" {
  account_role_name = snowflake_account_role.transformer.name
  privileges        = ["USAGE", "OPERATE"]

  on_account_object {
    object_type = "WAREHOUSE"
    object_name = snowflake_warehouse.compute.name
  }
}

resource "snowflake_grant_privileges_to_account_role" "analyst_db" {
  account_role_name = snowflake_account_role.analyst.name
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "DATABASE"
    object_name = snowflake_database.sales.name
  }
}

# Future grants: the analyst can read tables dbt has not created yet. Without
# this, every new mart needs a manual grant and someone eventually forgets.
resource "snowflake_grant_privileges_to_account_role" "analyst_future_tables" {
  account_role_name = snowflake_account_role.analyst.name
  privileges        = ["SELECT"]

  on_schema_object {
    future {
      object_type_plural = "TABLES"
      in_schema          = "\"${snowflake_database.sales.name}\".\"ANALYTICS\""
    }
  }

  depends_on = [snowflake_schema.layers]
}

# ── GCP: the landing bucket ───────────────────────────────────────────────────

resource "google_storage_bucket" "landing" {
  name     = var.landing_bucket_name
  project  = var.gcp_project
  location = var.gcp_region

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  versioning {
    enabled = true
  }

  # The raw files are re-loadable, so keeping every version forever is paying to
  # store the same CSV a thousand times.
  lifecycle_rule {
    condition {
      num_newer_versions = 5
    }
    action {
      type = "Delete"
    }
  }
}

# ── The join between the two clouds ───────────────────────────────────────────
# Section 3 had to split this across two shell scripts: Snowflake mints the GCP
# service account when the integration is created, and the IAM grant cannot be
# written until it exists. Here the service account is a computed attribute, so
# the dependency graph orders both inside one apply. No key on either side —
# access is an IAM binding.

resource "snowflake_storage_integration_gcs" "sales" {
  name                      = "${var.name_prefix}GCS_SALES_INT"
  enabled                   = "true"
  storage_allowed_locations = ["gcs://${google_storage_bucket.landing.name}/${var.landing_prefix}"]
  comment                   = "Keyless GCS access for the sales landing bucket."
}

resource "google_storage_bucket_iam_member" "snowflake_reader" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${snowflake_storage_integration_gcs.sales.describe_output[0].service_account}"
}

resource "snowflake_file_format_csv" "source" {
  database = snowflake_database.sales.name
  schema   = "RAW"
  name     = "CSV_SOURCE"

  skip_header                  = 1
  field_optionally_enclosed_by = "\""
  null_if                      = [""]
  comment                      = "Source CSVs as delivered."

  depends_on = [snowflake_schema.layers]
}

resource "snowflake_stage_external_gcs" "sales" {
  database            = snowflake_database.sales.name
  schema              = "RAW"
  name                = "GCS_SALES_STAGE"
  url                 = "gcs://${google_storage_bucket.landing.name}/${var.landing_prefix}"
  storage_integration = snowflake_storage_integration_gcs.sales.name
  comment             = "Landing zone. Holds no credential."

  depends_on = [
    snowflake_schema.layers,
    google_storage_bucket_iam_member.snowflake_reader,
  ]
}

# ── The schedule ──────────────────────────────────────────────────────────────
# Terraform owns that the tasks exist, their schedule and their retry policy, not
# what they run: the procedure body and the dbt project are deployed by the
# pipeline, on a different cadence than the infrastructure.
#
# There are two DAGs, and exactly one of them is ever resumed:
#
#   bootstrap     TASK_LOAD_RAW         truncate + COPY all files
#                 TASK_AUDIT_CLONE      zero-copy clone of the database
#                 TASK_AUDIT_DBT        dbt build --full-refresh --target audit
#                 TASK_RUN_DBT          dbt build --full-refresh
#                 TASK_DROP_AUDIT_CLONE discard the clone
#
#   steady state  TASK_LOAD_RAW_APPEND  COPY only files RAW has not seen
#                 TASK_AUDIT_CLONE_INCREMENTAL / TASK_AUDIT_DBT_INCREMENTAL
#                 TASK_RUN_DBT_INCREMENTAL  dbt build  (marts MERGE in place)
#                 TASK_DROP_AUDIT_CLONE_INCREMENTAL
#
# Both are write-audit-publish: the dbt build runs against a clone taken after
# the load and reaches production only if every test passed there. A Snowflake
# child task runs only when its predecessor succeeded, so the `after` edges below
# are the enforcement -- there is no separate gate to keep in sync.
#
# Both are declared so a fresh account comes up able to do either; `started`
# selects one, and the validation on var.upsert_tasks_started stops an apply
# putting both on the same 03:00 schedule -- the bootstrap would wipe what the
# upsert added. They share var.load_cron on purpose: same landing window, and
# only one root task is ever live to consume it.

resource "snowflake_task" "load_raw" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_LOAD_RAW"
  warehouse = snowflake_warehouse.compute.name
  started   = var.tasks_started

  schedule {
    using_cron = var.load_cron
  }

  sql_statement = "CALL ${snowflake_database.sales.name}.RAW.SP_LOAD_RAW_FROM_GCS()"

  user_task_timeout_ms            = 1800000
  task_auto_retry_attempts        = 2
  suspend_task_after_num_failures = 3
  comment                         = "Truncate + COPY RAW from the GCS stage. Idempotent."

  depends_on = [snowflake_schema.layers]
}

# ── The audit gate ────────────────────────────────────────────────────────────
# dbt tests a model after writing it, so building straight at production means a
# failing test is found with the bad rows already published. These two nodes run
# the identical build against a zero-copy clone first; production is written only
# if that succeeded.
#
# Publishing is a second build, not a swap of the audited tables: ALTER TABLE ...
# SWAP WITH across databases leaves production's foreign keys pointing at the
# clone, and dropping the clone then drops the constraint silently.

resource "snowflake_task" "audit_clone" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_AUDIT_CLONE"
  warehouse = snowflake_warehouse.compute.name
  started   = var.tasks_started
  after     = [snowflake_task.load_raw.fully_qualified_name]

  sql_statement = "CREATE OR REPLACE DATABASE ${local.db}_AUDIT CLONE ${local.db} DATA_RETENTION_TIME_IN_DAYS = 0"

  user_task_timeout_ms = 1800000
  comment              = "Zero-copy clone taken after the load: same RAW, same marts, no storage."
}

resource "snowflake_task" "audit_dbt" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_AUDIT_DBT"
  warehouse = snowflake_warehouse.compute.name
  started   = var.tasks_started
  after     = [snowflake_task.audit_clone.fully_qualified_name]

  sql_statement = "EXECUTE DBT PROJECT ${snowflake_database.sales.name}.ANALYTICS.DBT_SALES args='build --full-refresh --target audit'"

  user_task_timeout_ms = 3600000
  comment              = "The gate: all 23 tests and 4 contracts, inside the clone. Failure stops the publish."
}

resource "snowflake_task" "run_dbt" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_RUN_DBT"
  warehouse = snowflake_warehouse.compute.name
  started   = var.tasks_started
  after     = [snowflake_task.audit_dbt.fully_qualified_name]

  # --full-refresh, because this is the bootstrap DAG: the marts are incremental,
  # so without the flag dbt MERGEs into tables that no longer match a truncated RAW.
  sql_statement = "EXECUTE DBT PROJECT ${snowflake_database.sales.name}.ANALYTICS.DBT_SALES args='build --full-refresh'"

  user_task_timeout_ms = 3600000
  comment              = "dbt build --full-refresh: models + the 23 tests declared in marts.yml."
}

# A plain child rather than a FINALIZER: a failed audit should leave the clone
# behind to be inspected. The clone task's CREATE OR REPLACE clears it next run.
resource "snowflake_task" "drop_audit_clone" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_DROP_AUDIT_CLONE"
  warehouse = snowflake_warehouse.compute.name
  started   = var.tasks_started
  after     = [snowflake_task.run_dbt.fully_qualified_name]

  sql_statement = "DROP DATABASE IF EXISTS ${local.db}_AUDIT"

  user_task_timeout_ms = 600000
  comment              = "Discard the audit clone. Runs only on a successful publish."
}

# ── Steady state ──────────────────────────────────────────────────────────────
# The DAG in orchestration/tasks_upsert.sql. Nothing truncates and nothing is
# replaced: new files append to RAW and dbt MERGEs them into the existing tables,
# so the marts keep their identity, grants, COMMENTs and Time Travel window.

resource "snowflake_task" "load_raw_append" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_LOAD_RAW_APPEND"
  warehouse = snowflake_warehouse.compute.name
  started   = var.upsert_tasks_started

  schedule {
    using_cron = var.load_cron
  }

  # No truncate. COPY INTO keeps 64 days of per-file load history and skips what
  # it has already loaded, so re-running is safe and only new files move.
  sql_statement = "CALL ${snowflake_database.sales.name}.RAW.SP_LOAD_RAW_APPEND()"

  user_task_timeout_ms            = 1800000
  task_auto_retry_attempts        = 2
  suspend_task_after_num_failures = 3
  comment                         = "COPY newly-landed GCS files into RAW. No truncate; COPY load history is the idempotency."

  depends_on = [snowflake_schema.layers]
}

resource "snowflake_task" "audit_clone_incremental" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_AUDIT_CLONE_INCREMENTAL"
  warehouse = snowflake_warehouse.compute.name
  started   = var.upsert_tasks_started
  after     = [snowflake_task.load_raw_append.fully_qualified_name]

  sql_statement = "CREATE OR REPLACE DATABASE ${local.db}_AUDIT CLONE ${local.db} DATA_RETENTION_TIME_IN_DAYS = 0"

  user_task_timeout_ms = 1800000
  comment              = "Zero-copy clone: carries the current marts, so the audit MERGEs exactly as production will."
}

resource "snowflake_task" "audit_dbt_incremental" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_AUDIT_DBT_INCREMENTAL"
  warehouse = snowflake_warehouse.compute.name
  started   = var.upsert_tasks_started
  after     = [snowflake_task.audit_clone_incremental.fully_qualified_name]

  sql_statement = "EXECUTE DBT PROJECT ${snowflake_database.sales.name}.ANALYTICS.DBT_SALES args='build --target audit'"

  user_task_timeout_ms = 3600000
  comment              = "The gate. Matters more here: an unaudited bad build MERGEs and only --full-refresh clears it."
}

resource "snowflake_task" "drop_audit_clone_incremental" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_DROP_AUDIT_CLONE_INCREMENTAL"
  warehouse = snowflake_warehouse.compute.name
  started   = var.upsert_tasks_started
  after     = [snowflake_task.run_dbt_incremental.fully_qualified_name]

  sql_statement = "DROP DATABASE IF EXISTS ${local.db}_AUDIT"

  user_task_timeout_ms = 600000
  comment              = "Discard the audit clone. Runs only on a successful publish."
}

resource "snowflake_task" "run_dbt_incremental" {
  database  = snowflake_database.sales.name
  schema    = "ANALYTICS"
  name      = "TASK_RUN_DBT_INCREMENTAL"
  warehouse = snowflake_warehouse.compute.name
  started   = var.upsert_tasks_started
  after     = [snowflake_task.audit_dbt_incremental.fully_qualified_name]

  # No --full-refresh: the entire difference from TASK_RUN_DBT. The marts are
  # incremental models with a unique_key, so dbt MERGEs and updates them in place.
  sql_statement = "EXECUTE DBT PROJECT ${snowflake_database.sales.name}.ANALYTICS.DBT_SALES args='build'"

  user_task_timeout_ms = 3600000
  comment              = "dbt build: MERGE into the existing marts + the 23 tests declared in marts.yml."
}
