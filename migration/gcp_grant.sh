#!/usr/bin/env bash
# Stage 2: grant the Snowflake-minted service account read access on the bucket,
# then create the stage and load.
#
# The credential model is the point. GCS grants objectViewer to the identity
# Snowflake minted for the integration; no key is generated, stored, rotated or
# pasted anywhere, and revoking access is an IAM change.

set -euo pipefail

BUCKET="${GCS_BUCKET:-dataviz-506201-sales-landing}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> reading the service account off the integration"
SA=$(snow sql -c default --format json \
        -q "desc storage integration GCS_SALES_INT;" \
     | python3 -c "import sys,json;print([r['property_value'] for r in json.load(sys.stdin) if r['property']=='STORAGE_GCP_SERVICE_ACCOUNT'][0])")

echo "    ${SA}"

echo "==> granting objectViewer on gs://${BUCKET}"
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
    --member="serviceAccount:${SA}" \
    --role="roles/storage.objectViewer" >/dev/null

echo "==> creating the stage so the binding can be tested"
snow sql -c default -q "
create or replace stage SALES_DW.RAW.GCS_SALES_STAGE
    url = 'gcs://${BUCKET}/sales/'
    storage_integration = GCS_SALES_INT
    file_format = SALES_DW.RAW.CSV_SOURCE;
" >/dev/null

echo "==> waiting for the binding to propagate"
# The IAM grant takes a minute or two to reach Snowflake's side, so the first LIST
# reliably fails. Exhausting the retries is a real failure, not something to fall
# through: otherwise the load runs against a stage it cannot read and the error
# points at COPY instead of at IAM.
READABLE=0
for i in $(seq 1 10); do
    if snow sql -c default -q "list @SALES_DW.RAW.GCS_SALES_STAGE;" >/dev/null 2>&1; then
        echo "    stage readable"
        READABLE=1
        break
    fi
    echo "    attempt ${i}/10 -- not yet, retrying in 15s"
    sleep 15
done

if [ "${READABLE}" -ne 1 ]; then
    echo "ERROR: @SALES_DW.RAW.GCS_SALES_STAGE still unreadable after 10 attempts." >&2
    echo "       Check the objectViewer binding on gs://${BUCKET} for ${SA}." >&2
    exit 1
fi

echo "==> creating the stage, loading, reconciling"
snow sql -c default -f "${REPO_ROOT}/migration/snowflake_gcs_stage.sql"
