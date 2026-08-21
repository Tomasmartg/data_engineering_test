# Dev. The prefix is what keeps dev and prod from colliding in one account.
#
# NOTE: database_name is SALES_DW_TF, not SALES_DW. The live SALES_DW was built by
# hand in Sections 2-4 and is not Terraform-managed, so a distinct name keeps
# `plan` a clean set of creates. See answers-5-terraform.md.

name_prefix   = ""
database_name = "SALES_DW_TF"

database_retention_days = 1
schema_retention_days = {
  RAW       = 1
  STAGING   = 1
  ANALYTICS = 7
}

warehouse_name         = "COMPUTE_WH_TF"
warehouse_size         = "XSMALL"
warehouse_auto_suspend = 60
warehouse_min_clusters = 1
warehouse_max_clusters = 1

gcp_project         = "dataviz-506201"
gcp_region          = "us-east4"
landing_bucket_name = "dataviz-506201-sales-landing-tf-dev"
landing_prefix      = "sales/"

# Never on a schedule in dev -- neither DAG.
tasks_started        = false
upsert_tasks_started = false
