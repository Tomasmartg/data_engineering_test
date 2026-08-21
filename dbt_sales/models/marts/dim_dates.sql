-- Generated rather than loaded -- a calendar has no source system. The range is
-- deliberately wider than the current data so out-of-period facts still join.
--
-- Incremental for object identity, not for volume: 12,784 rows would rebuild in
-- seconds. A calendar day never changes, so the MERGE is a no-op on existing
-- keys and only ever extends the range. What the identity buys is the foreign
-- key. fact_sales declares FK date_key -> dim_dates, and Snowflake drops a
-- foreign key when its *parent* is replaced. As a plain table this model was
-- recreated on every run while incremental fact_sales survived, so each run
-- silently left the fact with two of its three declared foreign keys. Keeping
-- the relation in place keeps the constraint in place.

{{ config(
    materialized = 'incremental',
    incremental_strategy = 'merge',
    unique_key = 'date_key',
    on_schema_change = 'fail'
) }}

select
    d::date                 as date_key,
    year(d)::number(4, 0)   as year,
    month(d)::number(2, 0)  as month,
    day(d)::number(2, 0)    as day
from (
    select dateadd(day, seq4(), date '2000-01-01') as d
    from table(generator(rowcount => 12784))
)
where d <= date '2034-12-31'
