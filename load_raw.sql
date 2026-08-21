-- Section 2.2 -- land the source CSVs in Snowflake, untransformed.
-- The only step that moves data into Snowflake; everything after it (typing,
-- validation, the ISO transform, the dimensional model) is dbt's job and runs
-- in-warehouse -- see dbt_sales/.
--
--     snow sql -c default -f load_raw.sql

USE WAREHOUSE COMPUTE_WH;
CREATE DATABASE IF NOT EXISTS SALES_DW;
USE DATABASE SALES_DW;

CREATE SCHEMA IF NOT EXISTS RAW;
CREATE SCHEMA IF NOT EXISTS STAGING;
CREATE SCHEMA IF NOT EXISTS ANALYTICS;

USE SCHEMA RAW;

CREATE OR REPLACE FILE FORMAT CSV_SOURCE
    TYPE = CSV
    SKIP_HEADER = 1
    FIELD_OPTIONALLY_ENCLOSED_BY = '"'
    EMPTY_FIELD_AS_NULL = TRUE;

CREATE OR REPLACE STAGE SALES_LOAD FILE_FORMAT = CSV_SOURCE;

PUT 'file://data/customers.csv' @SALES_LOAD AUTO_COMPRESS = TRUE OVERWRITE = TRUE;
PUT 'file://data/products.csv'  @SALES_LOAD AUTO_COMPRESS = TRUE OVERWRITE = TRUE;
PUT 'file://data/sales.csv'     @SALES_LOAD AUTO_COMPRESS = TRUE OVERWRITE = TRUE;

-- All VARCHAR so no row can fail to load on a type error: a malformed value is
-- quarantined downstream, not lost. The _ columns are load lineage -- file, line
-- and arrival time.
CREATE OR REPLACE TABLE RAW_CUSTOMERS (
    CUSTOMER_ID VARCHAR, NAME VARCHAR, EMAIL VARCHAR, COUNTRY VARCHAR,
    _FILENAME VARCHAR, _ROW_NUMBER NUMBER, _LOADED_AT TIMESTAMP_NTZ
);

CREATE OR REPLACE TABLE RAW_PRODUCTS (
    PRODUCT_ID VARCHAR, PRODUCT_NAME VARCHAR, CATEGORY VARCHAR, PRICE VARCHAR,
    _FILENAME VARCHAR, _ROW_NUMBER NUMBER, _LOADED_AT TIMESTAMP_NTZ
);

CREATE OR REPLACE TABLE RAW_SALES (
    TRANSACTION_ID VARCHAR, DATE VARCHAR, CUSTOMER_ID VARCHAR,
    PRODUCT_ID VARCHAR, AMOUNT VARCHAR,
    _FILENAME VARCHAR, _ROW_NUMBER NUMBER, _LOADED_AT TIMESTAMP_NTZ
);

COPY INTO RAW_CUSTOMERS
    FROM (
        SELECT $1, $2, $3, $4,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
        FROM @SALES_LOAD/customers.csv.gz
    )
    FILE_FORMAT = (FORMAT_NAME = CSV_SOURCE);

COPY INTO RAW_PRODUCTS
    FROM (
        SELECT $1, $2, $3, $4,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
        FROM @SALES_LOAD/products.csv.gz
    )
    FILE_FORMAT = (FORMAT_NAME = CSV_SOURCE);

COPY INTO RAW_SALES
    FROM (
        SELECT $1, $2, $3, $4, $5,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, CURRENT_TIMESTAMP()
        FROM @SALES_LOAD/sales.csv.gz
    )
    FILE_FORMAT = (FORMAT_NAME = CSV_SOURCE);

-- Country -> ISO alpha-3 as an in-warehouse Python UDF: pycountry ships the
-- official ISO 3166 tables and is in Snowflake's Anaconda channel, so the lookup
-- runs next to the data. NULL when the name does not resolve -- dbt decides what
-- to do about that.
CREATE OR REPLACE FUNCTION ANALYTICS.ISO_ALPHA3(country STRING)
RETURNS STRING
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('pycountry')
HANDLER = 'to_alpha3'
AS
$$
import pycountry

# ISO 3166 has no entry under these short forms.
ALIASES = {"UK": "GBR"}

def to_alpha3(country):
    if country is None:
        return None
    name = country.strip()
    if name in ALIASES:
        return ALIASES[name]
    try:
        return pycountry.countries.lookup(name).alpha_3
    except LookupError:
        return None
$$;

SELECT 'RAW_CUSTOMERS' AS table_name, COUNT(*) AS row_count FROM RAW_CUSTOMERS
UNION ALL SELECT 'RAW_PRODUCTS', COUNT(*) FROM RAW_PRODUCTS
UNION ALL SELECT 'RAW_SALES',    COUNT(*) FROM RAW_SALES
ORDER BY table_name;
