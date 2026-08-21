-- Types match the 2.1 DDL; the contract in marts.yml keeps it that way.
--
-- Incremental MERGE on customer_id, so the table keeps its object identity --
-- grants, COMMENTs and the 90-day Time Travel window all survive.
-- `dbt build --full-refresh` is the bootstrap and the only thing that replaces it.
--
-- The source is read in full every run, not filtered to newly-landed rows: one
-- scan of a 95-row view, and self-healing -- a row that failed validation on one
-- delivery and passes on the next is picked up, with no watermark. At Section 3
-- volumes this gains a `_loaded_at` predicate under is_incremental() and stops
-- being self-healing.
--
-- on_schema_change = 'fail' is required with an enforced contract, and 'fail'
-- rather than 'append_new_columns' is the match for marts.yml: drift from the
-- contract is a bug to surface, not a column to absorb silently.

{{ config(
    materialized = 'incremental',
    incremental_strategy = 'merge',
    unique_key = 'customer_id',
    on_schema_change = 'fail'
) }}

select
    customer_id::number(38, 0)      as customer_id,
    customer_name::varchar(200)     as name,
    email::varchar(320)             as email,
    country::varchar(3)             as country
from {{ ref('stg_customers') }}
where reject_reason is null
