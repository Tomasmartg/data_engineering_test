# Prod. Same modules, different numbers — the difference between environments is
# this file, not a second copy of the configuration.

name_prefix   = "PRD_"
database_name = "SALES_DW"

database_retention_days = 7
schema_retention_days = {
  RAW       = 7
  STAGING   = 7
  ANALYTICS = 90
}

warehouse_name = "COMPUTE_WH"
# Sized for the ~200M rows Section 3 plans for, not for the 2,823 in the demo.
warehouse_size         = "MEDIUM"
warehouse_auto_suspend = 300
warehouse_min_clusters = 1
warehouse_max_clusters = 3

gcp_project         = "dataviz-506201"
gcp_region          = "us-east4"
landing_bucket_name = "dataviz-506201-sales-landing-prod"
landing_prefix      = "sales/"

# Prod is the only environment on a schedule, and nightly it runs the steady-state
# DAG: append what landed, MERGE it into the marts. The bootstrap DAG truncates
# RAW and rebuilds every mart -- a once-per-lifetime operation run by hand; on a
# cron it would throw away every prior delivery. variables.tf fails the plan if
# both are true.
tasks_started        = false
upsert_tasks_started = true
