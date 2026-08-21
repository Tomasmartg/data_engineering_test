output "database" {
  description = "Database the marts land in."
  value       = snowflake_database.sales.name
}

output "warehouse" {
  description = "Warehouse dbt and the tasks run on."
  value       = snowflake_warehouse.compute.name
}

output "stage" {
  description = "External stage the load reads from."
  value       = "@${snowflake_database.sales.name}.RAW.${snowflake_stage_external_gcs.sales.name}"
}

output "landing_bucket" {
  description = "GCS bucket the source files land in."
  value       = "gs://${google_storage_bucket.landing.name}/${var.landing_prefix}"
}

# Not a secret: an identity GCS grants read to, not a credential. Section 3 had to
# read this back from `desc storage integration` by hand.
output "snowflake_service_account" {
  description = "GCP service account Snowflake minted for the integration."
  value       = snowflake_storage_integration_gcs.sales.describe_output[0].service_account
}

# Both DAGs are declared; `started` selects one. The variable validation on
# upsert_tasks_started guarantees at most one of these reads "started".
output "tasks" {
  description = "The scheduled pipeline. Bootstrap replaces, steady state merges."
  value = {
    bootstrap = {
      root  = snowflake_task.load_raw.fully_qualified_name
      child = snowflake_task.run_dbt.fully_qualified_name
      state = var.tasks_started ? "started" : "suspended"
    }
    steady_state = {
      root  = snowflake_task.load_raw_append.fully_qualified_name
      child = snowflake_task.run_dbt_incremental.fully_qualified_name
      state = var.upsert_tasks_started ? "started" : "suspended"
    }
  }
}
