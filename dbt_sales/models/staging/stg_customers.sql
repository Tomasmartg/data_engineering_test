-- Types the raw customer rows and resolves Country to ISO alpha-3. Nothing is
-- filtered: every row survives carrying a reject_reason; the marts decide.

with source as (

    select * from {{ source('raw', 'raw_customers') }}

),

typed as (

    select
        try_cast(customer_id as number(38, 0))  as customer_id,
        nullif(trim(name), '')                  as customer_name,
        nullif(trim(email), '')                 as email,
        nullif(trim(country), '')               as country_source,
        {{ iso_alpha3('country') }}             as country,
        _filename,
        _row_number,
        _loaded_at,
        -- Newest delivery wins: RAW accumulates, so a repeated key is a
        -- correction and occurrence 1 must be the latest version.
        row_number() over (
            partition by try_cast(customer_id as number(38, 0))
            order by _loaded_at desc, _filename desc, _row_number
        )                                       as _occurrence
    from source

)

select
    customer_id,
    customer_name,
    email,
    country,
    country_source,
    _filename,
    _row_number,
    _loaded_at,
    case
        when customer_id is null
            then 'customer_id is not an integer'
        when _occurrence > 1
            then 'duplicate customer_id'
        when customer_name is null
            then 'name is empty'
        when country is null
            then 'country ' || coalesce(country_source, '(null)') || ' does not resolve to ISO 3166'
    end as reject_reason
from typed
