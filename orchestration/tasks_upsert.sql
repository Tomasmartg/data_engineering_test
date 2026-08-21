-- Section 6b — the steady-state (upsert) DAG.
--
-- tasks.sql is the FIRST-RUN path: it truncates RAW and full-refreshes every
-- mart. Right for a bootstrap, wrong once files keep landing -- truncating throws
-- away every prior delivery, so a second file does not add to the warehouse, it
-- becomes the whole warehouse.
--
-- This DAG is the other half. Nothing is truncated and nothing is replaced:
--
--   node 1   SP_LOAD_RAW_APPEND()   COPY the files RAW has not seen, no TRUNCATE
--   node 2   CREATE DATABASE CLONE  zero-copy clone of SALES_DW, taken post-load
--   node 3   EXECUTE DBT PROJECT    dbt build --target audit -- into the clone
--   node 4   EXECUTE DBT PROJECT    dbt build -- MERGE into the existing marts
--   node 5   DROP DATABASE          discard the clone
--
-- Nodes 2-4 are write-audit-publish: every test runs against a faithful copy
-- before production is written, so a failing build is caught instead of
-- published. A child task runs only when its parent succeeded, which is the
-- entire enforcement mechanism.
--
-- Same dbt project object as the bootstrap, without --full-refresh: the marts are
-- incremental models with a unique_key, so dbt MERGEs and the tables keep their
-- object identity -- grants, COMMENTs, clustering and the 90-day Time Travel
-- window all survive. Only the load stays a stored procedure; COPY INTO from an
-- external stage is ingestion, not something dbt does.
--
-- The two DAGs must never be resumed at the same time. The SUSPENDs below make
-- the handover explicit.

USE ROLE ACCOUNTADMIN;
USE WAREHOUSE COMPUTE_WH;
USE DATABASE SALES_DW;
USE SCHEMA RAW;

-- ── Handover ──────────────────────────────────────────────────────────────────
-- Idempotent: harmless if the bootstrap DAG was already suspended.
ALTER TASK IF EXISTS SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE   SUSPEND;
ALTER TASK IF EXISTS SALES_DW.ANALYTICS.TASK_RUN_DBT            SUSPEND;
ALTER TASK IF EXISTS SALES_DW.ANALYTICS.TASK_AUDIT_DBT          SUSPEND;
ALTER TASK IF EXISTS SALES_DW.ANALYTICS.TASK_AUDIT_CLONE        SUSPEND;
ALTER TASK IF EXISTS SALES_DW.ANALYTICS.TASK_LOAD_RAW           SUSPEND;


-- ══ Node 1: append new files to RAW ═══════════════════════════════════════════
--
-- WHY THERE IS NO TRUNCATE. COPY INTO keeps 64 days of per-file load history on
-- the target table and skips any file it has already loaded -- the whole
-- idempotency mechanism here: an unchanged bucket loads zero rows, one new file
-- loads exactly that file. The bootstrap needed TRUNCATE only because RAW was
-- first loaded from the *internal* stage, so the GCS copies were unknown to load
-- history. Once tasks.sql has run against the GCS stage that history exists, and
-- the truncate stops being necessary and starts destroying data.
--
-- WHY PATTERN, NOT A FILENAME. tasks.sql names @stage/sales.csv literally and can
-- only ever see one file. A landing bucket receives sales_2026-08-21.csv,
-- sales_2026-08-22.csv, ... so the load must match a shape, not a name.
--
-- The `[^/]*` is load-bearing: Snowflake matches PATTERN against the whole path
-- and the stage prefix is .../sales/, so a naive '.*sales.*[.]csv' would also
-- match sales/customers.csv and load customers into RAW_SALES. Forbidding a '/'
-- before the extension confines each pattern to the file name.
--
-- FORCE is deliberately not set: FORCE = TRUE reloads files already in load
-- history, exactly the duplicate-everything behaviour this replaces.

CREATE OR REPLACE PROCEDURE SALES_DW.RAW.SP_LOAD_RAW_APPEND()
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
    c INTEGER;
    p INTEGER;
    s INTEGER;
BEGIN
    BEGIN TRANSACTION;

    COPY INTO SALES_DW.RAW.RAW_CUSTOMERS
        FROM (
            SELECT $1, $2, $3, $4,
                   METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
            FROM @SALES_DW.RAW.GCS_SALES_STAGE
        )
        PATTERN = '.*customers[^/]*[.]csv([.]gz)?'
        FILE_FORMAT = (FORMAT_NAME = SALES_DW.RAW.CSV_SOURCE);

    COPY INTO SALES_DW.RAW.RAW_PRODUCTS
        FROM (
            SELECT $1, $2, $3, $4,
                   METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
            FROM @SALES_DW.RAW.GCS_SALES_STAGE
        )
        PATTERN = '.*products[^/]*[.]csv([.]gz)?'
        FILE_FORMAT = (FORMAT_NAME = SALES_DW.RAW.CSV_SOURCE);

    COPY INTO SALES_DW.RAW.RAW_SALES
        FROM (
            SELECT $1, $2, $3, $4, $5,
                   METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
            FROM @SALES_DW.RAW.GCS_SALES_STAGE
        )
        PATTERN = '.*sales[^/]*[.]csv([.]gz)?'
        FILE_FORMAT = (FORMAT_NAME = SALES_DW.RAW.CSV_SOURCE);

    COMMIT;

    SELECT count(*) INTO :c FROM SALES_DW.RAW.RAW_CUSTOMERS;
    SELECT count(*) INTO :p FROM SALES_DW.RAW.RAW_PRODUCTS;
    SELECT count(*) INTO :s FROM SALES_DW.RAW.RAW_SALES;

    RETURN 'RAW after append -- customers=' || :c || ' products=' || :p || ' sales=' || :s;
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;


-- ══ The DAG ═══════════════════════════════════════════════════════════════════
-- Same schedule and failure policy as the bootstrap DAG: 03:00 UTC, an hour after
-- the 02:00 landing window Section 3 assumes. No credential appears here -- the
-- tasks run as their owning role, @GCS_SALES_STAGE authenticates through the IAM
-- binding, and the DBT PROJECT object runs against the invoking role.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_LOAD_RAW_APPEND
    WAREHOUSE = COMPUTE_WH
    SCHEDULE = 'USING CRON 0 3 * * * UTC'
    USER_TASK_TIMEOUT_MS = 1800000          -- 30 min; fail loudly rather than hang
    TASK_AUTO_RETRY_ATTEMPTS = 2            -- transient GCS/warehouse blips
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3     -- stop paging on a broken pipeline
    -- ERROR_INTEGRATION = SALES_ALERTS     -- no notification integration exists
    --                                         on this account.
AS
    CALL SALES_DW.RAW.SP_LOAD_RAW_APPEND();

-- ── Audit clone ───────────────────────────────────────────────────────────────
-- Write-audit-publish, the steady-state half. Identical in shape to the
-- bootstrap DAG's -- see orchestration/tasks.sql for the full rationale -- and
-- it matters more here: this DAG MERGEs, so an unaudited bad build does not just
-- publish wrong rows, it folds them into tables that --full-refresh is the only
-- thing that clears.
--
-- The clone carries the current marts, so the MERGE the audit performs is the
-- MERGE production is about to perform, against the same RAW.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_AUDIT_CLONE_INCREMENTAL
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 1800000
    AFTER SALES_DW.ANALYTICS.TASK_LOAD_RAW_APPEND
AS
    CREATE OR REPLACE DATABASE SALES_DW_AUDIT CLONE SALES_DW
        DATA_RETENTION_TIME_IN_DAYS = 0;

-- The gate: all 23 tests and the four contracts, inside the clone. A child task
-- runs only when its predecessor succeeded, so a failure here means the publish
-- below never starts and ANALYTICS keeps the last good build.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_AUDIT_DBT_INCREMENTAL
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 3600000
    AFTER SALES_DW.ANALYTICS.TASK_AUDIT_CLONE_INCREMENTAL
AS
    EXECUTE DBT PROJECT SALES_DW.ANALYTICS.DBT_SALES args='build --target audit';

-- ── Publish ───────────────────────────────────────────────────────────────────
-- No --full-refresh: the entire difference from TASK_RUN_DBT. The marts MERGE on
-- their unique_key and are updated in place. `build` = run + test, so the 23
-- tests in marts.yml still gate the pipeline -- for the second time, now as a
-- regression check on a build already proven against the same input.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_RUN_DBT_INCREMENTAL
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 3600000
    AFTER SALES_DW.ANALYTICS.TASK_AUDIT_DBT_INCREMENTAL
AS
    EXECUTE DBT PROJECT SALES_DW.ANALYTICS.DBT_SALES args='build';

-- A plain child rather than a FINALIZER, so a failed audit leaves SALES_DW_AUDIT
-- in place to be inspected; the clone task's CREATE OR REPLACE clears it next run.

CREATE OR REPLACE TASK SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE_INCREMENTAL
    WAREHOUSE = COMPUTE_WH
    USER_TASK_TIMEOUT_MS = 600000
    AFTER SALES_DW.ANALYTICS.TASK_RUN_DBT_INCREMENTAL
AS
    DROP DATABASE IF EXISTS SALES_DW_AUDIT;


-- ── Activation ────────────────────────────────────────────────────────────────
-- Shipped SUSPENDED. To turn it on, resume the child before the root:
--
--     ALTER TASK SALES_DW.ANALYTICS.TASK_DROP_AUDIT_CLONE_INCREMENTAL RESUME;
--     ALTER TASK SALES_DW.ANALYTICS.TASK_RUN_DBT_INCREMENTAL          RESUME;
--     ALTER TASK SALES_DW.ANALYTICS.TASK_AUDIT_DBT_INCREMENTAL        RESUME;
--     ALTER TASK SALES_DW.ANALYTICS.TASK_AUDIT_CLONE_INCREMENTAL      RESUME;
--     ALTER TASK SALES_DW.ANALYTICS.TASK_LOAD_RAW_APPEND              RESUME;
--
-- To verify without waiting for 03:00 UTC:
--
--     EXECUTE TASK SALES_DW.ANALYTICS.TASK_LOAD_RAW_APPEND;
