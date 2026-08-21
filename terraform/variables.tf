# No secret is declared here and none should be. The Snowflake provider reads
# key-pair auth from ~/.snowflake/config.toml (or SNOWFLAKE_* environment
# variables); GCP uses application-default credentials.

variable "name_prefix" {
  description = "Prefix on every Snowflake object name. This is what separates environments in one account."
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[A-Z0-9_]*$", var.name_prefix))
    error_message = "Snowflake identifiers are upper-case here by convention; use A-Z, 0-9 and _."
  }
}

variable "database_name" {
  description = "Database name, before the prefix."
  type        = string
  default     = "SALES_DW"
}

variable "database_retention_days" {
  description = "Default Time Travel window for the database."
  type        = number
  default     = 1
}

variable "schema_retention_days" {
  description = "Time Travel per layer. RAW is reloadable and gets the cheap setting; ANALYTICS is what the business reports off."
  type        = map(number)
  default = {
    RAW       = 1
    STAGING   = 1
    ANALYTICS = 90
  }
}

variable "warehouse_name" {
  description = "Warehouse name, before the prefix."
  type        = string
  default     = "COMPUTE_WH"
}

variable "warehouse_size" {
  description = "Warehouse size."
  type        = string
  default     = "XSMALL"
}

variable "warehouse_auto_suspend" {
  description = "Seconds of idle before the warehouse suspends."
  type        = number
  default     = 600
}

variable "warehouse_min_clusters" {
  type    = number
  default = 1
}

variable "warehouse_max_clusters" {
  type    = number
  default = 1
}

variable "gcp_project" {
  description = "GCP project holding the landing bucket."
  type        = string
}

variable "gcp_region" {
  description = "Bucket location. Must match the Snowflake account's region or the load pays egress."
  type        = string
  default     = "us-east4"
}

variable "landing_bucket_name" {
  description = "Landing bucket. Globally unique across GCS."
  type        = string
}

variable "landing_prefix" {
  description = "Prefix inside the bucket the integration is pinned to."
  type        = string
  default     = "sales/"
}

variable "load_cron" {
  description = "Cron for the root task, in the task's own timezone suffix form."
  type        = string
  default     = "0 3 * * * UTC"
}

variable "tasks_started" {
  description = "Whether the tasks are resumed on create. Kept false outside prod so a non-prod account does not burn credits on a schedule."
  type        = bool
  default     = false
}

variable "upsert_tasks_started" {
  description = "Whether the steady-state (append + MERGE) DAG is resumed on create. Mutually exclusive with tasks_started."
  type        = bool
  default     = false

  # The two DAGs disagree about whether RAW accumulates, so resuming both means
  # the 03:00 bootstrap wipes what the 03:00 upsert just added, and which wins is
  # a race. Terraform is the one place that could resume both without a human
  # reading orchestration/tasks_upsert.sql first, so the interlock belongs here --
  # a plan-time failure, not a runbook note.
  validation {
    condition     = !(var.upsert_tasks_started && var.tasks_started)
    error_message = "tasks_started and upsert_tasks_started cannot both be true: the bootstrap DAG truncates RAW and the steady-state DAG appends to it. Run the bootstrap once by hand, then set tasks_started = false and upsert_tasks_started = true."
  }
}
