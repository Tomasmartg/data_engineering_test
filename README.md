# Sales warehouse — Data Engineer Skills Challenge 2026

A sales star schema on Snowflake: loaded from GCS, transformed with dbt, scheduled with Snowflake
tasks, and described in Terraform. Everything here was executed against a live account.

**Result:** `ANALYTICS.FACT_SALES` = **2,823 rows / $10,032,628.85**, with 23 dbt tests passing.

## What is here

| Path | What it does |
|---|---|
| `dbt_sales/` | The transformation. 3 staging views, 5 marts, a Type 2 snapshot, 23 tests, enforced contracts, and the metadata in `marts.yml` / `sources.yml` |
| `load_raw.sql` | Initial landing load into `RAW.*` from an internal stage, plus the `ISO_ALPHA3` UDF |
| `migration/gcp_setup.sh` | The GCS leg, stage 1: bucket, upload, storage integration |
| `migration/gcp_grant.sh` | The GCS leg, stage 2: reads the service account off the integration, grants IAM, loads. Split from stage 1 because Snowflake mints that identity only when the integration is created |
| `migration/snowflake_gcs_stage.sql` | External stage, `COPY INTO`, and `HASH_AGG` reconciliation between source and target |
| `migration/architecture.mmd` | The pipeline diagram, source and rendered (`.svg`, `.png`) |
| `orchestration/tasks.sql` | The **bootstrap** DAG: truncate-and-reload procedure, then `dbt build --full-refresh` — audited against a clone before it publishes. Correct exactly once |
| `orchestration/tasks_upsert.sql` | The **steady-state** DAG: appends newly-landed GCS files to `RAW`, then `dbt build` — the incremental models MERGE into the existing marts. Same clone-audit gate. Nothing is truncated or replaced |
| `orchestration/run_pipeline.sh` | The same bootstrap pipeline from a shell, calling the same procedure |
| `terraform/` | Database, schemas, warehouse, roles, grants, bucket, integration, stage, tasks. **Planned, never applied** |
| `data_products/sales_star/README.md` | The data product doc — grain, consumers, limitations, how to change it safely |
| `data/` | The three source CSVs, and `prepare_csvs.py` which builds them from the public dataset |

## Running it

Needs the `snow` CLI with key-pair auth, `gcloud` authenticated, and Python 3.11+.

```bash
# 1. Land the raw tables
snow sql -c default -f load_raw.sql

# 2. GCS leg — two stages, because the IAM grant needs the service account that
#    Snowflake only mints once the integration exists.
migration/gcp_setup.sh     # bucket + upload + storage integration
migration/gcp_grant.sh     # IAM binding, then stage + COPY + reconcile

# 3. Transform
python3 -m venv .venv && .venv/bin/pip install dbt-snowflake
cd dbt_sales
export SNOWFLAKE_ACCOUNT=... SNOWFLAKE_USER=... \
       SNOWFLAKE_PRIVATE_KEY_PATH=$HOME/.snowflake/keys/snowflake_key.p8
../.venv/bin/dbt build --profiles-dir . --full-refresh   # PASS=32 WARN=0 ERROR=0  (8 models + 1 snapshot + 23 tests)
cd ..

# 3b. Deploy the same project into Snowflake as a DBT PROJECT object — this is what
#     the tasks in step 4 execute, so it has to exist before them. `--source` cannot
#     resolve a path containing the accent in this repo's directory name — copy
#     dbt_sales/ to a plain path and deploy from there if it fails.
rm -rf dbt_sales/target dbt_sales/logs
snow dbt deploy SALES_DW.ANALYTICS.DBT_SALES \
    --source dbt_sales --profiles-dir dbt_sales \
    --default-target dev --dbt-version 1.11.11

# 4. Schedule it — creates the tasks, resumes them, forces one run
snow sql -c default -f orchestration/tasks.sql

# 4b. Hand over to the steady-state DAG once files start landing in the bucket.
#     Suspends the bootstrap tasks, then creates the append + MERGE DAG SUSPENDED.
snow sql -c default -f orchestration/tasks_upsert.sql

# 5. Or run the same pipeline locally — logs to orchestration/logs/run_<ts>.log
./orchestration/run_pipeline.sh

# 6. Infrastructure — plan only, nothing is applied
cd terraform && terraform init && terraform plan -var-file=envs/dev.tfvars
```

Step 4 is the only step that leaves anything running; step 4b suspends those two again on
its way to creating the steady-state pair. Stopping after step 4:

```bash
snow sql -c default -q "
  alter task SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE suspend;
  alter task SALES_DW.ANALYTICS.TASK_RUN_DBT          suspend;
  alter task SALES_DW.ANALYTICS.TASK_AUDIT_DBT        suspend;
  alter task SALES_DW.ANALYTICS.TASK_AUDIT_CLONE      suspend;
  alter task SALES_DW.ANALYTICS.TASK_LOAD_RAW         suspend;"
```

and after 4b, the other two — they are created suspended, so this is only needed if you
resumed them:

```bash
snow sql -c default -q "
  alter task SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE_INCREMENTAL suspend;
  alter task SALES_DW.ANALYTICS.TASK_RUN_DBT_INCREMENTAL          suspend;
  alter task SALES_DW.ANALYTICS.TASK_AUDIT_DBT_INCREMENTAL        suspend;
  alter task SALES_DW.ANALYTICS.TASK_AUDIT_CLONE_INCREMENTAL      suspend;
  alter task SALES_DW.ANALYTICS.TASK_LOAD_RAW_APPEND              suspend;"
```

## Notes

**Nothing is published before it is tested.** `dbt build` writes a model and *then* tests it, so
pointing it straight at production means a failing test is discovered with the rows it rejects
already visible to every consumer — the pipeline fails *after* doing the damage. Both DAGs and
`run_pipeline.sh` therefore build twice: first into `SALES_DW_AUDIT`, a zero-copy clone taken after
the load, and against production only if all 23 tests and 4 contracts passed there. A Snowflake
child task runs only when its predecessor succeeded, so the DAG edge *is* the gate; in the shell
it is `set -e`.

The clone is taken after the load, so it holds this run's `RAW` **and** the current marts — an
incremental MERGE in the audit does exactly what it will do in production. It costs ~15s and no
storage until something is written to it.

Verified by injecting a product with a category outside `accepted_values`: the audit build failed
(`ERROR=1`), the *clone* ended up holding the bad row — which is precisely what production used to
do — and production stayed at 109 products and 2,823 fact rows, untouched.

Publishing is a second build rather than a swap of the audited tables, and that is deliberate.
`ALTER TABLE … SWAP WITH` across databases leaves production's foreign keys pointing into the clone,
and `DROP DATABASE` then removes the constraint with no error — verified on a scratch pair on this
account, and the same silent-FK-loss that made `dim_dates` incremental. What makes the second build
sound is that it is the same code over the same input: `RAW` is written only by node 1, which has
already finished, and no model reads a clock. The cost is one extra build; at Section 3 volumes the
thing to reconsider is the FK declarations, not the audit.


**Two DAGs, one of them runs.** `tasks.sql` truncates `RAW` and runs the dbt project with
`--full-refresh` — a full extract into a clean build, which is right exactly once. Run it a second
time after a new file lands and the previous deliveries are gone. `tasks_upsert.sql` is the steady
state: `COPY INTO` without `TRUNCATE`, relying on Snowflake's 64-day per-file load history to load
only files it has not seen, then the same dbt project *without* the flag. The two disagree about
whether `RAW` accumulates, so resuming both would double-count; `tasks_upsert.sql` suspends the
bootstrap tasks at the top.

**The marts are incremental dbt models.** `dim_customers`, `dim_products` and `fact_sales` use
`incremental_strategy: merge` with a `unique_key`, so a steady-state run updates the existing tables
in place — they keep their object identity, grants, `COMMENT`s, clustering and 90-day Time Travel
window. Verified against the live account: after a plain `dbt build` the three tables' `CREATED`
timestamps are unchanged and only `LAST_ALTERED` moves, at 2,823 rows / $10,032,628.85 and PASS=32.
Only the load stays a stored procedure, because `COPY INTO` from an external stage is ingestion and
not something dbt does.

**A redelivered key is a correction.** With `RAW` accumulating, the `_occurrence` window in
`stg_*.sql` orders newest delivery first, so the MERGE sees the latest version of a key and the
older ones are quarantined as duplicates. The limit of a MERGE is that it cannot retract: a
transaction that goes *invalid* on redelivery keeps its last good row in the fact table until a
`--full-refresh`. `DATA_QUALITY_REJECTS` reports the bad delivery either way, so the discrepancy is
visible rather than silent.

**Region.** The Snowflake account is on `GCP_US_EAST4`, so the landing bucket is in `us-east4` too —
same region, same cloud, no egress charge and no transfer service in the path.

**2,823 is not the raw row count.** 2,826 sales rows land in `RAW`; eight records across the three
files fail validation and are quarantined in `DATA_QUALITY_REJECTS` rather than dropped or silently
corrected. A pipeline that "fixed" them in flight would be one you could not reconcile.

**The tasks ship SUSPENDED.** The 03:00 UTC schedule is real and was verified by two forced runs
(identical `HASH_AGG` both times, proving the load is idempotent), but leaving it live would burn
credits nightly reloading three static files.

**Terraform was never applied.** `init` / `validate` / `plan` only, against `SALES_DW_TF` rather
than the live database so the plan is a clean 20 creates instead of a misleading diff. None of those
objects exist in the account.

**No credentials in this repo.** dbt and Terraform read them from the environment; GCS access is a
storage integration — an IAM binding, not a stored key.
