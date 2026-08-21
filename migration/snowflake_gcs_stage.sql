-- The GCS -> Snowflake leg: external stage, load, reconcile.
--
-- ── Prerequisites, done once, outside this file ───────────────────────────────
-- The CSVs land in the bucket by hand (or, in a real pipeline, by BigQuery's
-- EXPORT DATA, which writes straight to GCS):
--
--     gsutil mb -l us-east4 gs://dataviz-506201-sales-landing
--     gsutil cp data/*.csv  gs://dataviz-506201-sales-landing/sales/
--
-- Then the integration, which is what makes the access keyless:
--
--     CREATE STORAGE INTEGRATION GCS_SALES_INT
--         TYPE = EXTERNAL_STAGE  STORAGE_PROVIDER = 'GCS'  ENABLED = TRUE
--         STORAGE_ALLOWED_LOCATIONS = ('gcs://dataviz-506201-sales-landing/sales/');
--
-- Snowflake mints the GCP service account when that runs, so it cannot be known
-- in advance: read it back, then grant it read, and only in that order.
--
--     DESC STORAGE INTEGRATION GCS_SALES_INT;   -- STORAGE_GCP_SERVICE_ACCOUNT
--     gsutil iam ch serviceAccount:<that>:objectViewer gs://dataviz-506201-sales-landing
--
-- The binding takes a minute or two to propagate; LIST @stage fails with a
-- permissions error until it does. That is expected.
--
-- The load targets RAW_*_GCS, not RAW_*: the Section 2.2 tables are what the
-- marts are built on, and overwriting them to prove a point about migration
-- risks the row counts for no gain. Loading in parallel and reconciling is the
-- same proof.

USE WAREHOUSE COMPUTE_WH;
USE DATABASE SALES_DW;
USE SCHEMA RAW;

-- The stage holds no credential: it points at the integration, which points at a
-- GCP service account GCS has granted read access.
CREATE OR REPLACE STAGE GCS_SALES_STAGE
    URL = 'gcs://dataviz-506201-sales-landing/sales/'
    STORAGE_INTEGRATION = GCS_SALES_INT
    FILE_FORMAT = CSV_SOURCE;

LIST @GCS_SALES_STAGE;

CREATE OR REPLACE TABLE RAW_CUSTOMERS_GCS LIKE RAW_CUSTOMERS;
CREATE OR REPLACE TABLE RAW_PRODUCTS_GCS  LIKE RAW_PRODUCTS;
CREATE OR REPLACE TABLE RAW_SALES_GCS     LIKE RAW_SALES;

COPY INTO RAW_CUSTOMERS_GCS
    FROM (
        SELECT $1, $2, $3, $4,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
        FROM @GCS_SALES_STAGE/customers.csv
    )
    FILE_FORMAT = (FORMAT_NAME = CSV_SOURCE);

COPY INTO RAW_PRODUCTS_GCS
    FROM (
        SELECT $1, $2, $3, $4,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
        FROM @GCS_SALES_STAGE/products.csv
    )
    FILE_FORMAT = (FORMAT_NAME = CSV_SOURCE);

COPY INTO RAW_SALES_GCS
    FROM (
        SELECT $1, $2, $3, $4, $5,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
        FROM @GCS_SALES_STAGE/sales.csv
    )
    FILE_FORMAT = (FORMAT_NAME = CSV_SOURCE);

-- ── Reconciliation ────────────────────────────────────────────────────────────
-- Row counts catch a truncated transfer and nothing else; the hash is the real
-- check. HASH_AGG over the business columns is order-independent and
-- value-sensitive, so a mangled encoding, a shifted column or a trailing space
-- shows up as a different number.

SELECT 'customers' AS entity,
       (SELECT count(*) FROM RAW_CUSTOMERS)     AS local_rows,
       (SELECT count(*) FROM RAW_CUSTOMERS_GCS) AS gcs_rows,
       (SELECT hash_agg(customer_id, name, email, country) FROM RAW_CUSTOMERS)     AS local_hash,
       (SELECT hash_agg(customer_id, name, email, country) FROM RAW_CUSTOMERS_GCS) AS gcs_hash
UNION ALL
SELECT 'products',
       (SELECT count(*) FROM RAW_PRODUCTS),
       (SELECT count(*) FROM RAW_PRODUCTS_GCS),
       (SELECT hash_agg(product_id, product_name, category, price) FROM RAW_PRODUCTS),
       (SELECT hash_agg(product_id, product_name, category, price) FROM RAW_PRODUCTS_GCS)
UNION ALL
SELECT 'sales',
       (SELECT count(*) FROM RAW_SALES),
       (SELECT count(*) FROM RAW_SALES_GCS),
       (SELECT hash_agg(transaction_id, date, customer_id, product_id, amount) FROM RAW_SALES),
       (SELECT hash_agg(transaction_id, date, customer_id, product_id, amount) FROM RAW_SALES_GCS);

-- Pass/fail, as a cutover gate would express it.
SELECT
    CASE WHEN (SELECT count(*) FROM RAW_CUSTOMERS) = (SELECT count(*) FROM RAW_CUSTOMERS_GCS)
          AND (SELECT count(*) FROM RAW_PRODUCTS)  = (SELECT count(*) FROM RAW_PRODUCTS_GCS)
          AND (SELECT count(*) FROM RAW_SALES)     = (SELECT count(*) FROM RAW_SALES_GCS)
          AND (SELECT hash_agg(customer_id, name, email, country) FROM RAW_CUSTOMERS)
            = (SELECT hash_agg(customer_id, name, email, country) FROM RAW_CUSTOMERS_GCS)
          AND (SELECT hash_agg(product_id, product_name, category, price) FROM RAW_PRODUCTS)
            = (SELECT hash_agg(product_id, product_name, category, price) FROM RAW_PRODUCTS_GCS)
          AND (SELECT hash_agg(transaction_id, date, customer_id, product_id, amount) FROM RAW_SALES)
            = (SELECT hash_agg(transaction_id, date, customer_id, product_id, amount) FROM RAW_SALES_GCS)
         THEN 'PASS' ELSE 'FAIL' END AS cutover_gate;

-- What COPY recorded. Load history is per file and lasts 64 days, which is what
-- makes re-running the pipeline safe: an already-loaded file is skipped.
SELECT file_name, status, row_count, row_parsed, error_count, last_load_time
FROM TABLE(information_schema.copy_history(
    TABLE_NAME => 'SALES_DW.RAW.RAW_SALES_GCS',
    START_TIME => dateadd(hour, -1, current_timestamp())));
