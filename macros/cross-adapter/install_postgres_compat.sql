{# Postgres compat helpers (EXPERIMENTAL -- Postgres 16+).

    Postgres has no TRY_CAST / SAFE_CAST, no QUALIFY, no `* EXCLUDE`, and a
    different JSON / regexp / date vocabulary. The package's `postgres` arms
    cover the syntax; the handful of things that need a FUNCTION (a cast that
    returns NULL instead of raising, a format-string parse that returns NULL)
    live in one dedicated schema, created by this macro.

    Consumers call it from `on-run-start`, next to the DuckDB one (each is a
    no-op off its own adapter):

        on-run-start:
          - "{{ nexus.install_duckdb_compat() }}"
          - "{{ nexus.install_postgres_compat() }}"

    The schema defaults to `nexus_compat`; override with

        vars:
          nexus:
            postgres:
              compat_schema: my_schema

    Every call the package makes is schema-qualified through
    `nexus.compat_fn()`, so nothing here depends on `search_path`.

    Properties:
      - Idempotent: CREATE SCHEMA IF NOT EXISTS + CREATE OR REPLACE FUNCTION.
      - Safe when several dbt invocations start at once: the whole install
        runs under one session-level advisory lock, so two installers never
        interleave their catalog updates ("tuple concurrently updated").
        Within ONE invocation dbt runs on-run-start once, before any model
        thread starts.
      - The safe casts are plain SQL functions over `pg_input_is_valid()`
        (Postgres 16+): no exception block, so no subtransaction per row, the
        planner can inline them, and they are PARALLEL SAFE.
      - Volatility is declared honestly. Casts whose result depends only on
        the input are IMMUTABLE (numeric, bigint, integer, double precision,
        boolean, jsonb, uuid, interval). Casts that read the session's
        DateStyle / TimeZone (date, timestamp, timestamptz, and the
        format-string parsers) are STABLE -- marking them IMMUTABLE would let
        Postgres bake a session-dependent answer into an index.

    What is installed (all in the compat schema):

      safe_numeric(text)            -> numeric            NULL when not a number
      safe_bigint(text)             -> bigint
      safe_integer(text)            -> integer
      safe_double(text)             -> double precision
      safe_boolean(text)            -> boolean
      safe_jsonb(text)              -> jsonb              NULL when not JSON
      safe_uuid(text)               -> uuid
      safe_interval(text)           -> interval
      safe_date(text)               -> date
      safe_timestamp(text)          -> timestamp          (without time zone)
      safe_timestamptz(text)        -> timestamptz
      safe_to_timestamp(text, fmt)  -> timestamp          to_timestamp() with a
                                                          format; NULL on failure
      safe_to_date(text, fmt)       -> date               to_date() ditto
      json_text(jsonb)              -> text               scalar as bare text:
                                                          string unquoted, number
                                                          / boolean as written,
                                                          JSON null -> NULL

    No-op on non-Postgres targets -- returns an empty string.
#}
{% macro install_postgres_compat() %}
{%- if target.type != 'postgres' -%}
{%- else -%}
{%- set s = nexus.compat_schema() -%}
select pg_advisory_lock(hashtext('nexus.install_postgres_compat'));

create schema if not exists {{ s }};

create or replace function {{ s }}.safe_numeric(v text) returns numeric
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'numeric') then v::numeric end $nexus$;

create or replace function {{ s }}.safe_bigint(v text) returns bigint
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'bigint') then v::bigint end $nexus$;

create or replace function {{ s }}.safe_integer(v text) returns integer
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'integer') then v::integer end $nexus$;

create or replace function {{ s }}.safe_double(v text) returns double precision
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'double precision') then v::double precision end $nexus$;

create or replace function {{ s }}.safe_boolean(v text) returns boolean
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'boolean') then v::boolean end $nexus$;

create or replace function {{ s }}.safe_jsonb(v text) returns jsonb
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'jsonb') then v::jsonb end $nexus$;

create or replace function {{ s }}.safe_uuid(v text) returns uuid
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'uuid') then v::uuid end $nexus$;

create or replace function {{ s }}.safe_interval(v text) returns interval
  language sql immutable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'interval') then v::interval end $nexus$;

-- Session-dependent (DateStyle / TimeZone): STABLE, not IMMUTABLE.
create or replace function {{ s }}.safe_date(v text) returns date
  language sql stable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'date') then v::date end $nexus$;

create or replace function {{ s }}.safe_timestamp(v text) returns timestamp
  language sql stable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'timestamp') then v::timestamp end $nexus$;

create or replace function {{ s }}.safe_timestamptz(v text) returns timestamptz
  language sql stable parallel safe
  as $nexus$ select case when pg_input_is_valid(v, 'timestamptz') then v::timestamptz end $nexus$;

-- Format-string parsers. to_timestamp()/to_date() have no validity probe, so
-- these two do need an exception block (one subtransaction per call, and
-- therefore not parallel safe).
create or replace function {{ s }}.safe_to_timestamp(v text, fmt text) returns timestamp
  language plpgsql stable
  as $nexus$
begin
  return to_timestamp(v, fmt)::timestamp;
exception when others then
  return null;
end
$nexus$;

create or replace function {{ s }}.safe_to_date(v text, fmt text) returns date
  language plpgsql stable
  as $nexus$
begin
  return to_date(v, fmt);
exception when others then
  return null;
end
$nexus$;

-- A JSON scalar as bare text (what BigQuery's JSON_VALUE and Snowflake's
-- variant::string give): strings unquoted, JSON null -> SQL NULL, objects
-- and arrays -> NULL.
create or replace function {{ s }}.json_text(v jsonb) returns text
  language sql immutable parallel safe
  as $nexus$
    select case when jsonb_typeof(v) in ('string', 'number', 'boolean') then v #>> '{}' end
  $nexus$;

select pg_advisory_unlock(hashtext('nexus.install_postgres_compat'));
{%- endif -%}
{% endmacro %}


{# The schema the Postgres compat functions live in. #}
{% macro compat_schema() -%}
{{- var('nexus', {}).get('postgres', {}).get('compat_schema', 'nexus_compat') -}}
{%- endmacro %}


{# Schema-qualified name of a Postgres compat function:
     {{ nexus.compat_fn('safe_numeric') }}(amount_text)
   Postgres only -- other adapters have native equivalents. #}
{% macro compat_fn(name) -%}
{{- nexus.compat_schema() }}.{{ name -}}
{%- endmacro %}
