{#
  dbt's default prefixes a custom schema with the target schema, which would
  produce ANALYTICS_STAGING. Use the configured name as written instead.
#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {%- if custom_schema_name is none -%}
        {{ target.schema }}
    {%- else -%}
        {{ custom_schema_name | trim }}
    {%- endif -%}
{%- endmacro %}


{#
  Wraps the in-warehouse Python UDF so the database name is never hardcoded in
  a model.
#}
{% macro iso_alpha3(column_name) -%}
    {{ target.database }}.ANALYTICS.ISO_ALPHA3({{ column_name }})
{%- endmacro %}
