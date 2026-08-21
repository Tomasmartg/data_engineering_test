-- Section 6 — the scheduled pipeline.
--
-- Five nodes: reload RAW from the Section 3 GCS stage, clone the database, run
-- the Section 2.4 dbt project against the clone, and only then run it against
-- production -- write-audit-publish, so no test failure is ever discovered after
-- the rows it rejects are already visible. Neither reimplements anything — the
-- load reuses the COPY statements from migration/snowflake_gcs_stage.sql.
--
--     TASK_LOAD_RAW -> TASK_AUDIT_CLONE -> TASK_AUDIT_DBT -> TASK_RUN_DBT
--                                                          -> TASK_DROP_AUDIT_CLONE
--
-- THIS IS THE BOOTSTRAP DAG -- one full extract, one clean build, correct
-- exactly once. Once files start arriving in the bucket, hand over to
-- orchestration/tasks_upsert.sql, which appends only unseen files and MERGEs
-- instead of replacing. The two DAGs disagree about whether RAW accumulates, so
-- only one may ever be resumed.
--
-- The activation block at the bottom resumes both tasks and forces one run to
-- verify them. Suspend them again afterwards -- nothing here should sit on a
-- nightly schedule reloading three static files.

USE ROLE ACCOUNTADMIN;
USE WAREHOUSE COMPUTE_WH;
USE DATABASE SALES_DW;
USE SCHEMA RAW;

-- ── The load, as a procedure ──────────────────────────────────────────────────
-- In a procedure, not inline in the task body: the task body stays one statement,
-- and run_pipeline.sh CALLs the same definition rather than a second one that
-- drifts.
--
-- WHY TRUNCATE FIRST. COPY INTO appends, and RAW was loaded in Section 2.2 from
-- an *internal* stage, so COPY's per-file load history does not recognise the
-- *GCS* copies of the same files — a naive COPY would append a second 2,826 rows
-- and double FACT_SALES. Truncating makes the task idempotent: RAW always lands
-- on the same 95/111/2826.
--
-- WHY IT IS SAFE. TRUNCATE TABLE is transactional in Snowflake — verified on a
-- scratch copy of RAW_PRODUCTS — so a failed COPY rolls every table back and RAW
-- is never left empty. It also clears the table's COPY load metadata, which is
-- what lets the same three files be re-read on the next run.
--
-- Replacing RAW wholesale is correct only because the source is a small full
-- daily extract. At the ~200M rows Section 3 sizes for, this becomes an
-- incremental merge on the _LOADED_AT watermark and the truncate goes away.

CREATE OR REPLACE PROCEDURE SALES_DW.RAW.SP_LOAD_RAW_FROM_GCS()
RETURNS STRING
LANGUAGE SQL
AS
$$
BEGIN
    BEGIN TRANSACTION;

    TRUNCATE TABLE SALES_DW.RAW.RAW_CUSTOMERS;
    TRUNCATE TABLE SALES_DW.RAW.RAW_PRODUCTS;
    TRUNCATE TABLE SALES_DW.RAW.RAW_SALES;

    COPY INTO SALES_DW.RAW.RAW_CUSTOMERS
        FROM (
            SELECT $1, $2, $3, $4,
                   METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
            FROM @SALES_DW.RAW.GCS_SALES_STAGE/customers.csv
        )
        FILE_FORMAT = (FORMAT_NAME = SALES_DW.RAW.CSV_SOURCE);

    COPY INTO SALES_DW.RAW.RAW_PRODUCTS
        FROM (
            SELECT $1, $2, $3, $4,
                   METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
            FROM @SALES_DW.RAW.GCS_SALES_STAGE/products.csv
        )
        FILE_FORMAT = (FORMAT_NAME = SALES_DW.RAW.CSV_SOURCE);

    COPY INTO SALES_DW.RAW.RAW_SALES
        FROM (
            SELECT $1, $2, $3, $4, $5,
                   METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
            FROM @SALES_DW.RAW.GCS_SALES_STAGE/sales.csv
        )
        FILE_FORMAT = (FORMAT_NAME = SALES_DW.RAW.CSV_SOURCE);

    COMMIT;

    RETURN 'RAW reloaded from @GCS_SALES_STAGE';
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;

-- ── Node 1: load ──────────────────────────────────────────────────────────────
-- 03:00 UTC, an hour after the 02:00 landing window Section 3 assumes. The task
-- holds no credential: it runs as its owning role and @GCS_SALES_STAGE
-- authenticates through the storage integration's IAM binding.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_LOAD_RAW
    WAREHOUSE = COMPUTE_WH
    SCHEDULE = 'USING CRON 0 3 * * * UTC'
    USER_TASK_TIMEOUT_MS = 1800000          -- 30 min; fail loudly rather than hang
    TASK_AUTO_RETRY_ATTEMPTS = 2            -- transient GCS/warehouse blips
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3     -- stop paging on a broken pipeline
    -- ERROR_INTEGRATION = SALES_ALERTS     -- failure alerting. Left off because
    --                                         no notification integration exists
    --                                         on this account.
AS
    CALL SALES_DW.RAW.SP_LOAD_RAW_FROM_GCS();

-- ── Node 2: the audit clone ─────────────────────────────────────────
-- WRITE-AUDIT-PUBLISH, part one.
--
-- `dbt build` runs a model and then tests it, so a failing test is discovered
-- with the bad rows already in ANALYTICS and already visible to every consumer;
-- the task then fails and, after SUSPEND_TASK_AFTER_NUM_FAILURES, the pipeline
-- stops -- having already published exactly what it was meant to catch. Moving
-- the tests in front of the write is the whole point of the next two nodes.
--
-- The clone is taken AFTER the load, so SALES_DW_AUDIT.RAW is the rows this run
-- just landed, and it carries the current marts too -- an incremental MERGE in
-- the audit does precisely what it will do in production. Zero-copy: ~15s and no
-- storage, because it shares production's micro-partitions until something is
-- written to it.
--
-- DATA_RETENTION_TIME_IN_DAYS = 0 because this database is dropped every run and
-- there is no reason to pay Time Travel on a scratch copy.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_AUDIT_CLONE
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 1800000
    AFTER SALES_DW.ANALYTICS.TASK_LOAD_RAW
AS
    CREATE OR REPLACE DATABASE SALES_DW_AUDIT CLONE SALES_DW
        DATA_RETENTION_TIME_IN_DAYS = 0;

-- ── Node 3: audit ───────────────────────────────────────────────────
-- The same project, the same args, against --target audit: every model built and
-- all 23 tests plus the four enforced contracts run inside the clone. Production
-- is not written to at all.
--
-- This is the gate. A Snowflake child task runs only when its predecessor
-- succeeded, so a failing test here means node 4 never starts and ANALYTICS
-- keeps the last good build. The failure surfaces in exactly the same place it
-- did before -- a failed task -- but now it surfaces *instead of* a publish
-- rather than after one.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_AUDIT_DBT
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 3600000
    AFTER SALES_DW.ANALYTICS.TASK_AUDIT_CLONE
AS
    EXECUTE DBT PROJECT SALES_DW.ANALYTICS.DBT_SALES
        args='build --full-refresh --target audit';

-- ── Node 4: publish ──────────────────────────────────────────────
-- Runs the dbt project object deployed in Section 2.4. `build` = run + test, so
-- the 23 tests in marts.yml gate the pipeline; a failing test fails the task.
--
-- --full-refresh is what makes this the bootstrap: the marts are incremental, so
-- without the flag dbt MERGEs into tables that no longer match the RAW this run
-- just truncated and reloaded.
--
-- WHY THIS IS A REBUILD AND NOT A SWAP. The obvious publish is to swap the
-- audited tables into production and skip the second build. It is wrong here,
-- and measurably so: ALTER TABLE ... SWAP WITH across databases leaves the
-- production table's foreign keys pointing at the clone, and DROP DATABASE then
-- removes the constraint without a word -- verified on a scratch pair on this
-- account. That is the same silent-FK-loss the dim_dates comment describes, so
-- publishing is a second build against production instead.
--
-- What makes the second build safe is that it is the same code over the same
-- input: RAW is written only by node 1, which has already finished, and no model
-- reads a clock or a sequence. Same input, same transformation, already-passing
-- tests. The cost is one extra build -- ~15s here. At Section 3 volumes this
-- becomes the expensive half of the pipeline and the trade to reconsider is the
-- FK declarations, not the audit.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_RUN_DBT
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 3600000
    AFTER SALES_DW.ANALYTICS.TASK_AUDIT_DBT
AS
    EXECUTE DBT PROJECT SALES_DW.ANALYTICS.DBT_SALES args='build --full-refresh';

-- ── Node 5: drop the clone ─────────────────────────────────────────
-- A plain child task, not a FINALIZER, on purpose: a finalizer runs whether the
-- DAG succeeded or failed, which would delete the evidence every time the audit
-- caught something. This way a failed audit leaves SALES_DW_AUDIT in place to be
-- queried -- the rejected build, exactly as dbt left it -- and node 2's
-- CREATE OR REPLACE clears it on the next run regardless.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 600000
    AFTER SALES_DW.ANALYTICS.TASK_RUN_DBT
AS
    DROP DATABASE IF EXISTS SALES_DW_AUDIT;

-- ── Activation ────────────────────────────────────────────────────────────────
-- Children must be resumed before the root, or the root runs alone.

ALTER TASK SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE RESUME;
ALTER TASK SALES_DW.ANALYTICS.TASK_RUN_DBT           RESUME;
ALTER TASK SALES_DW.ANALYTICS.TASK_AUDIT_DBT         RESUME;
ALTER TASK SALES_DW.ANALYTICS.TASK_AUDIT_CLONE       RESUME;
ALTER TASK SALES_DW.ANALYTICS.TASK_LOAD_RAW          RESUME;

-- Force one run now rather than waiting for 03:00 UTC.
EXECUTE TASK SALES_DW.ANALYTICS.TASK_LOAD_RAW;
