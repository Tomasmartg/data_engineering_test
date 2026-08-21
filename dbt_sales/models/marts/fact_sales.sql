-- Grain: one row per sales transaction.
--
-- The dimension joins are inner on purpose: a sales row whose customer or
-- product did not survive validation has no place in the fact table. Those rows
-- are not lost -- data_quality_rejects reports them with a reason.
--
-- Incremental MERGE on transaction_id, so a redelivered transaction is a
-- correction rather than a second row. `dbt build --full-refresh` is the
-- bootstrap and the only thing that replaces the table.
--
-- KNOWN LIMIT. A MERGE only inserts and updates. If a later file redelivers a
-- transaction with, say, an unparseable amount, the row drops out of the select
-- and the previous version stays -- correct data, but stale.
-- data_quality_rejects still reports the bad delivery, so the discrepancy is
-- visible rather than silent, and --full-refresh clears it. Retracting it
-- automatically needs a delete the incremental materialization does not offer.

{{ config(
    materialized = 'incremental',
    incremental_strategy = 'merge',
    unique_key = 'transaction_id',
    on_schema_change = 'fail',
    cluster_by = ['date_key']
) }}

with sales as (

    select * from {{ ref('stg_sales') }}
    where reject_reason is null

)

select
    s.transaction_id::number(38, 0) as transaction_id,
    s.date_key::date                as date_key,
    s.customer_id::number(38, 0)    as customer_id,
    s.product_id::number(38, 0)     as product_id,
    s.amount::number(18, 2)         as amount
from sales s
join {{ ref('dim_customers') }} c on c.customer_id = s.customer_id
join {{ ref('dim_products') }}  p on p.product_id  = s.product_id
join {{ ref('dim_dates') }}     d on d.date_key    = s.date_key
