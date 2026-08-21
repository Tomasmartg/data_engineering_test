with source as (

    select * from {{ source('raw', 'raw_sales') }}

),

typed as (

    select
        try_cast(transaction_id as number(38, 0))   as transaction_id,
        try_to_date(date, 'YYYY-MM-DD')             as date_key,
        date                                        as date_source,
        try_cast(customer_id as number(38, 0))      as customer_id,
        try_cast(product_id as number(38, 0))       as product_id,
        try_cast(amount as number(18, 2))           as amount,
        amount                                      as amount_source,
        _filename,
        _row_number,
        _loaded_at,
        -- Newest delivery wins: RAW accumulates, so a repeated key is a
        -- correction and occurrence 1 must be the latest version.
        row_number() over (
            partition by try_cast(transaction_id as number(38, 0))
            order by _loaded_at desc, _filename desc, _row_number
        )                                           as _occurrence
    from source

)

select
    transaction_id,
    date_key,
    customer_id,
    product_id,
    amount,
    _filename,
    _row_number,
    _loaded_at,
    case
        when transaction_id is null
            then 'transaction_id is not an integer'
        when _occurrence > 1
            then 'duplicate transaction_id'
        when date_key is null
            then 'date ' || coalesce(date_source, '(null)') || ' is not a valid date'
        when customer_id is null
            then 'customer_id is not an integer'
        when product_id is null
            then 'product_id is not an integer'
        when amount is null
            then 'amount ' || coalesce(amount_source, '(null)') || ' is not numeric'
        when amount <= 0
            then 'amount ' || to_varchar(amount) || ' is not positive'
    end as reject_reason
from typed
