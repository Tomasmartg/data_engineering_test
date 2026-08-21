-- Every row the pipeline refused to load, and why. The quarantine lives in the
-- warehouse rather than in a rejects CSV on someone's laptop, so it can be
-- queried, monitored and alerted on. A bad row is never repaired by guesswork
-- and never silently dropped -- it lands here with its file and line number.

with customers as (

    select
        'customers.csv'                                     as source_file,
        _row_number,
        'customer_id=' || coalesce(to_varchar(customer_id), '(invalid)') as record_key,
        reject_reason
    from {{ ref('stg_customers') }}
    where reject_reason is not null

),

products as (

    select
        'products.csv'                                      as source_file,
        _row_number,
        'product_id=' || coalesce(to_varchar(product_id), '(invalid)')  as record_key,
        reject_reason
    from {{ ref('stg_products') }}
    where reject_reason is not null

),

sales as (

    select
        'sales.csv'                                         as source_file,
        _row_number,
        'transaction_id=' || coalesce(to_varchar(transaction_id), '(invalid)') as record_key,
        reject_reason
    from {{ ref('stg_sales') }}
    where reject_reason is not null

),

-- Well-formed rows pointing at a dimension member that did not survive
-- validation. Snowflake does not enforce foreign keys, so referential integrity
-- is established here.
--
-- These three joins must stay in step with fact_sales's: any dimension that
-- model inner-joins is one a fact row can miss on, and an unreported miss is a
-- row that vanishes silently. dim_dates covers 2000-2034, so a transaction dated
-- outside that window parses cleanly and then fails to join.
orphans as (

    select
        'sales.csv'                                         as source_file,
        s._row_number,
        'transaction_id=' || to_varchar(s.transaction_id)   as record_key,
        case
            when c.customer_id is null
                then 'references unknown customer_id ' || to_varchar(s.customer_id)
            when p.product_id is null
                then 'references unknown product_id ' || to_varchar(s.product_id)
            else 'date ' || to_varchar(s.date_key) || ' is outside the calendar dimension'
        end                                                 as reject_reason
    from {{ ref('stg_sales') }} s
    left join {{ ref('dim_customers') }} c on c.customer_id = s.customer_id
    left join {{ ref('dim_products') }}  p on p.product_id  = s.product_id
    left join {{ ref('dim_dates') }}     d on d.date_key    = s.date_key
    where s.reject_reason is null
      and (c.customer_id is null or p.product_id is null or d.date_key is null)

)

select * from customers
union all select * from products
union all select * from sales
union all select * from orphans
