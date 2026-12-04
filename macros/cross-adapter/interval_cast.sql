{# Cross-adapter wrapper for casting an HH:MM:SS-style duration string
   into an INTERVAL type.

   Snowflake: `cast(s as interval hour(9) to second(0))` — with precision
              spec required for sub-second / over-24-hour durations.
   DuckDB:    `cast(s as interval)` — no precision spec; auto-parses
              HH:MM:SS and similar forms.

   Snowflake also has try_cast(s as interval ...). Match that with a
   `try` flag.
#}
{% macro interval_cast(column, try=false) %}
{%- if target.type == 'duckdb' -%}
  {%- if try -%}try_cast({{ column }} as interval)
  {%- else -%}cast({{ column }} as interval)
  {%- endif -%}
{%- elif target.type == 'bigquery' -%}
  {#- BigQuery: cast(s as interval) — same form as DuckDB. SAFE_CAST
      gives NULL on parse failure for the `try` branch. -#}
  {%- if try -%}safe_cast({{ column }} as interval)
  {%- else -%}cast({{ column }} as interval)
  {%- endif -%}
{%- elif target.type == 'postgres' -%}
  {#- Postgres: cast(s as interval) parses HH:MM:SS (and over-24-hour
      durations). The `try` form goes through the compat safe cast. -#}
  {%- if try -%}{{ nexus.compat_fn('safe_interval') }}(cast({{ column }} as text))
  {%- else -%}cast({{ column }} as interval)
  {%- endif -%}
{%- else -%}
  {%- if try -%}try_cast({{ column }} as interval hour(9) to second(0))
  {%- else -%}cast({{ column }} as interval hour(9) to second(0))
  {%- endif -%}
{%- endif -%}
{% endmacro %}
