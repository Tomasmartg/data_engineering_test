terraform {
  required_version = ">= 1.9"

  required_providers {
    snowflake = {
      source  = "snowflakedb/snowflake"
      version = "~> 2.0"
    }
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }

  # ── Remote state ────────────────────────────────────────────────────────────
  # Commented deliberately, not as a shortcut: enabling it makes `init` reach for
  # a bucket that does not exist in this account, and the runs recorded in
  # answers-5-terraform.md used the default local backend. GCS is the right
  # backend -- locking is built in and the bucket lives in the same project.
  # Uncomment once the state bucket exists.
  #
  # backend "gcs" {
  #   bucket = "dataviz-506201-tfstate"
  #   prefix = "sales-dw"
  #   # Object versioning on the bucket is what makes a corrupted state
  #   # recoverable. Turn it on before you need it.
  # }
}

# ── Credentials ───────────────────────────────────────────────────────────────
# Nothing sensitive here, and nothing sensitive belongs in a .tfvars file either.
# The provider block is empty on purpose: it reads every credential from the
# environment.
#
#   export SNOWFLAKE_ORGANIZATION_NAME=...      # e.g. ABCDEFG
#   export SNOWFLAKE_ACCOUNT_NAME=...           # e.g. XY12345
#   export SNOWFLAKE_USER=...
#   export SNOWFLAKE_AUTHENTICATOR=SNOWFLAKE_JWT
#   export SNOWFLAKE_PRIVATE_KEY="$(cat ~/.snowflake/keys/snowflake_key.p8)"
#   export SNOWFLAKE_ROLE=ACCOUNTADMIN
#
# So the private key never enters a .tf file, a .tfvars file, or the repository;
# in CI these come from the runner's secret store.
#
# The provider can also read a named profile from its own ~/.snowflake/config.toml
# format -- NOT the layout the snow CLI uses ([connections.<name>] vs the
# provider's [<name>]), so pointing it at an existing CLI config fails with
# "account is empty". Environment variables avoid the ambiguity.

provider "snowflake" {}

# GCP uses application-default credentials: `gcloud auth application-default
# login` locally, workload identity federation in CI. No service-account key file.
provider "google" {
  project = var.gcp_project
  region  = var.gcp_region
}
