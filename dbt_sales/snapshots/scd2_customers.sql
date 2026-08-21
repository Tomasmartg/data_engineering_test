{#
  SCD Type 2 history for the customer dimension, kept alongside the Type 1
  dim_customers rather than replacing it -- most queries want the current row and
  should keep using dim_customers.

  strategy: check rather than timestamp, because the source carries no updated_at
  column. check_cols writes a new version only when a tracked column changed.

  Sourced from stg_customers filtered to valid rows, not raw_customers: a row
  that failed validation is a reject, not a new version of the customer.
#}

{% snapshot scd2_customers %}

{{
    config(
      target_schema='ANALYTICS',
      unique_key='customer_id',
      strategy='check',
      check_cols=['name', 'email', 'country'],
      invalidate_hard_deletes=True,
      tags=['dimension', 'pii'],
      meta={
        'owner': 'data-platform',
        'contact': 'data-platform@example.com',
        'domain': 'sales',
        'sensitivity': 'pii',
        'freshness_sla': '24h'
      }
    )
}}

select
    customer_id,
    customer_name as name,
    email,
    country
from {{ ref('stg_customers') }}
where reject_reason is null

{% endsnapshot %}
