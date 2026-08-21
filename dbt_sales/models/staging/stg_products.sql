with source as (

    select * from {{ source('raw', 'raw_products') }}

),

typed as (

    select
        try_cast(product_id as number(38, 0))   as product_id,
        nullif(trim(product_name), '')          as product_name,
        nullif(trim(category), '')              as category,
        try_cast(price as number(12, 2))        as price,
        price                                   as price_source,
        _filename,
        _row_number,
        _loaded_at,
        -- Newest delivery wins: RAW accumulates, so a repeated key is a
        -- correction and occurrence 1 must be the latest version.
        row_number() over (
            partition by try_cast(product_id as number(38, 0))
            order by _loaded_at desc, _filename desc, _row_number
        )                                       as _occurrence
    from source

)

select
    product_id,
    product_name,
    category,
    price,
    _filename,
    _row_number,
    _loaded_at,
    case
        when product_id is null
            then 'product_id is not an integer'
        when _occurrence > 1
            then 'duplicate product_id'
        when product_name is null
            then 'product_name is empty'
        when price is null
            then 'price ' || coalesce(price_source, '(null)') || ' is not numeric'
        when price <= 0
            then 'price ' || to_varchar(price) || ' is not positive'
    end as reject_reason
from typed
