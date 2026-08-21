-- Incremental for the same reason as dim_customers: new product files merge into
-- this table rather than replacing it. See that model for the full rationale.

{{ config(
    materialized = 'incremental',
    incremental_strategy = 'merge',
    unique_key = 'product_id',
    on_schema_change = 'fail'
) }}

select
    product_id::number(38, 0)       as product_id,
    product_name::varchar(200)      as product_name,
    category::varchar(100)          as category,
    price::number(12, 2)            as price
from {{ ref('stg_products') }}
where reject_reason is null
