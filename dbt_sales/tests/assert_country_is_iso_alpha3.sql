-- A singular test: passes when it returns no rows.
-- Every loaded country must be a three-letter ISO 3166 alpha-3 code.

select customer_id, country
from {{ ref('dim_customers') }}
where country is null
   or not regexp_like(country, '^[A-Z]{3}$')
