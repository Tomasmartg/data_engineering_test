#!/usr/bin/env bash
# Stage 1 of the GCS -> Snowflake leg: create the landing bucket, upload the
# source files, create the storage integration. It stops there because stage 2's
# IAM binding needs the service account Snowflake mints when the integration is
# created, which cannot be known in advance.
#
# The bucket sits in the Snowflake account's region (GCP_US_EAST4): same-cloud,
# same-region, no egress charge, no transfer service.

set -euo pipefail

PROJECT="${GCP_PROJECT:-dataviz-506201}"
BUCKET="${GCS_BUCKET:-dataviz-506201-sales-landing}"
REGION="${GCS_REGION:-us-east4}"
PREFIX="sales"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> creating gs://${BUCKET} in ${REGION}"
gsutil mb -l "${REGION}" -p "${PROJECT}" "gs://${BUCKET}" || echo "    (already exists, continuing)"

echo "==> uploading source files"
gsutil -m cp "${REPO_ROOT}"/data/*.csv "gs://${BUCKET}/${PREFIX}/"

echo "==> objects in the bucket"
gsutil ls -l "gs://${BUCKET}/${PREFIX}/"

echo "==> creating the Snowflake storage integration"
snow sql -c default -q "
create storage integration if not exists GCS_SALES_INT
    type = external_stage
    storage_provider = 'GCS'
    enabled = true
    storage_allowed_locations = ('gcs://${BUCKET}/${PREFIX}/');
"

echo "==> the service account Snowflake wants authorised on the bucket"
snow sql -c default -q "desc storage integration GCS_SALES_INT;"

cat <<'MSG'

Next: grant that STORAGE_GCP_SERVICE_ACCOUNT read access on the bucket and create
the external stage. migration/gcp_grant.sh does both.
MSG
