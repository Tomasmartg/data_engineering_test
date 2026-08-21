#!/usr/bin/env bash
#
# The same pipeline the Snowflake tasks run, driven from a shell -- not a second
# implementation: step 1 CALLs the procedure TASK_LOAD_RAW calls, so the two paths
# cannot drift. The only difference is that dbt runs from this checkout rather
# than the deployed DBT PROJECT object.
#
# Write-audit-publish, same as the DAG: the build runs against a zero-copy clone
# first and touches production only if all 23 tests passed there.
#
# Usage:
#   export SNOWFLAKE_ACCOUNT=... SNOWFLAKE_USER=... SNOWFLAKE_PRIVATE_KEY_PATH=...
#   orchestration/run_pipeline.sh
#
# No credential is read or written here: snow uses the key-pair connection in
# ~/.snowflake/config.toml, dbt reads the three variables above.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DBT="$ROOT/.venv/bin/dbt"
CONN="${SNOWFLAKE_CONNECTION:-default}"

# ── Logging ───────────────────────────────────────────────────────────────────
# Every line is timestamped and tee'd to a per-run file, so a failed run leaves
# something to read afterwards. RUN_ID ties the log to the Snowflake query history.
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_DIR="${PIPELINE_LOG_DIR:-$ROOT/orchestration/logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/run_${RUN_ID}.log"
exec > >(tee -a "$LOG_FILE") 2>&1

log() { printf '%s  %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }

# Report the log path however the script exits -- the failure case most of all.
trap 'rc=$?; if [ $rc -eq 0 ]; then log "done  (log: $LOG_FILE)"; \
      else log "FAILED rc=$rc  (log: $LOG_FILE)"; fi' EXIT

# ── Retries ───────────────────────────────────────────────────────────────────
# Matches TASK_AUTO_RETRY_ATTEMPTS = 2 on TASK_LOAD_RAW: the same tolerance for a
# warehouse still resuming, a GCS blip, a dropped connection. Only the load is
# retried -- a failing dbt test is a data problem, and repeating it wastes credits.
retry() {
    local attempts=$1 delay=$2; shift 2
    local n=1
    until "$@"; do
        if [ "$n" -ge "$attempts" ]; then
            log "  attempt ${n}/${attempts} failed, giving up"
            return 1
        fi
        log "  attempt ${n}/${attempts} failed, retrying in ${delay}s"
        sleep "$delay"
        n=$((n + 1))
        delay=$((delay * 2))
    done
}

log "run ${RUN_ID} starting"
cd "$ROOT/dbt_sales"

log "==> 1/5  reload RAW from the GCS external stage"
# Truncate + COPY inside one transaction. Idempotent: re-running lands on the
# same 95 / 111 / 2826 rather than appending.
retry 3 15 snow sql -c "$CONN" -q "CALL SALES_DW.RAW.SP_LOAD_RAW_FROM_GCS();"

log "==> 2/5  source freshness gate"
# Deliberately AFTER the load. Freshness is measured on _LOADED_AT in RAW, so
# running it first asks "was the previous run recent?" -- and a no aborts the very
# run that would have fixed it: once 48h stale, the pipeline could never load
# again. After the load, the same thresholds (warn 24h / error 48h, in
# sources.yml) instead assert that this load landed data.
"$DBT" source freshness --profiles-dir .

log "==> 3/5  audit: clone the database, build into the clone"
# WRITE-AUDIT-PUBLISH. `dbt build` tests a model *after* writing it, so running it
# straight at production means a failing test is found with the rows it rejects
# already published. So the build runs twice: once against a zero-copy clone
# taken after the load, and against production only if that passed.
#
# The clone carries this run's RAW and the current marts, so an incremental MERGE
# here does exactly what it will do in production. `set -e` is the gate -- a
# non-zero dbt exit stops the script before step 4.
#
# Not a swap: ALTER TABLE ... SWAP WITH across databases leaves production's
# foreign keys pointing into the clone, and dropping the clone then removes them
# silently. Verified on this account -- see the note in orchestration/tasks.sql.
AUDIT_DB="${SNOWFLAKE_DATABASE:-SALES_DW}_AUDIT"
snow sql -c "$CONN" -q "create or replace database ${AUDIT_DB}
                            clone ${SNOWFLAKE_DATABASE:-SALES_DW}
                            data_retention_time_in_days = 0;"
"$DBT" build --profiles-dir . --target audit --full-refresh

log "==> 4/5  publish: dbt build --full-refresh (8 models + 1 snapshot + 23 tests)"
# Reached only if the audit passed. Same code over the same input -- RAW is
# written only by step 1, which has finished, and no model reads a clock -- so
# this reproduces the build the tests just accepted.
#
# --full-refresh matches step 1's truncate: the marts are incremental, so without
# the flag dbt would MERGE the reloaded rows into tables still holding the
# previous extract. This is the shell equivalent of the bootstrap DAG in
# tasks.sql; the steady-state path is tasks_upsert.sql.
"$DBT" build --profiles-dir . --full-refresh

# Dropped only on success, so a failed audit leaves the clone to be inspected.
snow sql -c "$CONN" -q "drop database if exists ${AUDIT_DB};"

log "==> 5/5  reconcile"
snow sql -c "$CONN" -q "
select count(*) as fact_rows, sum(amount) as revenue
from SALES_DW.ANALYTICS.FACT_SALES;"
