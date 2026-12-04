{# Small dialect shims shared by the package's models.

   CONTRACT: on bigquery / snowflake / duckdb every macro in this file
   renders EXACTLY the text the models carried inline before the postgres
   dialect was added (`current_timestamp()`, `string`, nothing at all for the
   DISTINCT ON pair, ...), so adopting them never changes compiled SQL on
   those adapters. Only the `postgres` arm is new.
#}


{# `current_timestamp()` everywhere it always was; Postgres spells the
   function without parentheses. (Named `now`, not `current_timestamp`, so it
   can never shadow dbt's own `current_timestamp` macro inside this package.) #}
{% macro now() -%}
{%- if target.type == 'postgres' -%}current_timestamp
{%- else -%}current_timestamp()
{%- endif -%}
{%- endmacro %}


{# The string type name the models write in `cast(x as string)`. BigQuery
   and Snowflake accept `string`; DuckDB gets it from install_duckdb_compat;
   Postgres has no such type, so it gets `text`. #}
{% macro string_type() -%}
{%- if target.type == 'postgres' -%}text
{%- else -%}string
{%- endif -%}
{%- endmacro %}


{# The type of an INSTANT: what the models write as `dbt.type_timestamp()`.
   Unchanged on bigquery / snowflake / duckdb (it IS `dbt.type_timestamp()`
   there). On Postgres dbt's answer is `timestamp without time zone`, which
   is a wall clock, not an instant: casting a `timestamptz` to it keeps
   whatever the SESSION's TimeZone makes of it, and a consumer reading the
   column back cannot tell what zone it was. BigQuery's TIMESTAMP and
   Snowflake's TIMESTAMP_TZ are instants, so on Postgres the event log's
   clocks (occurred_at, _ingested_at, _processed_at, valid_from, ...) are
   `timestamptz`. #}
{% macro type_timestamp() -%}
{%- if target.type == 'postgres' -%}timestamptz
{%- else -%}{{ dbt.type_timestamp() }}
{%- endif -%}
{%- endmacro %}


{# The same, for the places a model writes the bare word `timestamp` in a
   cast (`cast(null as timestamp)`): `timestamp` everywhere it always was,
   `timestamptz` on Postgres. #}
{% macro timestamp_type() -%}
{%- if target.type == 'postgres' -%}timestamptz
{%- else -%}timestamp
{%- endif -%}
{%- endmacro %}


{# ── QUALIFY row_number() ... = 1, on an adapter without QUALIFY ──────────

   Postgres has no QUALIFY. "Keep the first row per key" is native there as
   `SELECT DISTINCT ON (keys) ... ORDER BY keys, tiebreak`. The two macros
   below are the two halves of that statement and render NOTHING / the
   untouched QUALIFY on the other adapters:

       select {{ nexus.distinct_on('event_id') }}*
       from unioned
       {% if target.type == 'postgres' -%}
         {{ nexus.first_row_order_by('event_id', '_ingested_at desc') }}
       {%- else -%}
       qualify row_number() over (partition by event_id order by _ingested_at desc) = 1
       {%- endif %}

   or, for a new model with no legacy text to preserve, the one-call form
   `nexus.qualify_first_row(...)` below.

   NULL ordering: Postgres sorts NULLs as LARGER than every value (first
   under DESC, last under ASC); BigQuery sorts them as SMALLER. To keep "the
   latest row" meaning a row that HAS a timestamp, `first_row_order_by`
   appends `nulls last` to every `desc` term and `nulls first` to every other
   term that does not already say where its NULLs go -- i.e. BigQuery's
   order.
#}
{% macro distinct_on(partition_by) -%}
{%- if target.type == 'postgres' -%}distinct on ({{ partition_by }}) {% endif -%}
{%- endmacro %}

{% macro first_row_order_by(partition_by, order_by) -%}
order by {{ partition_by }}, {{ nexus.pg_null_order(order_by) }}
{%- endmacro %}

{# One-call QUALIFY for code with no legacy rendering to preserve. Put
   `{{ nexus.distinct_on(keys) }}` right after SELECT and this at the end of
   the same SELECT (after WHERE / GROUP BY, in place of QUALIFY). #}
{% macro qualify_first_row(partition_by, order_by) -%}
{%- if target.type == 'postgres' -%}
{{ nexus.first_row_order_by(partition_by, order_by) }}
{%- else -%}
qualify row_number() over (partition by {{ partition_by }} order by {{ order_by }}) = 1
{%- endif -%}
{%- endmacro %}

{# Make an ORDER BY list sort NULLs the way BigQuery does (see above). Splits
   on top-level commas only, so `coalesce(a, b) desc` is one term. #}
{% macro pg_null_order(order_by) -%}
{%- set terms = [] -%}
{%- set st = namespace(buf='', depth=0) -%}
{%- for ch in order_by -%}
  {%- if ch == '(' -%}{%- set st.depth = st.depth + 1 -%}{%- set st.buf = st.buf ~ ch -%}
  {%- elif ch == ')' -%}{%- set st.depth = st.depth - 1 -%}{%- set st.buf = st.buf ~ ch -%}
  {%- elif ch == ',' and st.depth == 0 -%}{%- do terms.append(st.buf | trim) -%}{%- set st.buf = '' -%}
  {%- else -%}{%- set st.buf = st.buf ~ ch -%}
  {%- endif -%}
{%- endfor -%}
{%- if st.buf | trim -%}{%- do terms.append(st.buf | trim) -%}{%- endif -%}
{%- set out = [] -%}
{%- for term in terms -%}
  {%- set low = term | lower -%}
  {%- if ' nulls ' in low -%}{%- do out.append(term) -%}
  {%- elif low.endswith(' desc') -%}{%- do out.append(term ~ ' nulls last') -%}
  {%- else -%}{%- do out.append(term ~ ' nulls first') -%}
  {%- endif -%}
{%- endfor -%}
{{- out | join(', ') -}}
{%- endmacro %}


{# ── Safe cast ────────────────────────────────────────────────────────────

   NULL instead of an error when the value does not fit the type.

     {{ nexus.try_cast('amount_text', 'numeric') }}
     {{ nexus.try_cast("payload ->> 'at'", 'timestamp') }}

   `type` is one of: string, int / integer, bigint, float / double, numeric /
   number / decimal, boolean / bool, date, timestamp, timestamptz, json,
   interval, uuid (Postgres only for the last one).

     BigQuery   safe_cast(x as <type>)
     Snowflake  try_cast(cast(x as string) as <type>)   (try_cast needs a string)
     DuckDB     try_cast(x as <type>)
     Postgres   <compat schema>.safe_<type>(cast(x as text))
#}
{% macro try_cast(expression, type) -%}
{%- set t = type | lower | trim -%}
{%- if t in ['string', 'varchar', 'text'] -%}{%- set k = 'string' -%}
{%- elif t in ['int', 'integer', 'int32'] -%}{%- set k = 'integer' -%}
{%- elif t in ['bigint', 'int64', 'long'] -%}{%- set k = 'bigint' -%}
{%- elif t in ['float', 'float64', 'double', 'double precision'] -%}{%- set k = 'double' -%}
{%- elif t in ['numeric', 'number', 'decimal'] -%}{%- set k = 'numeric' -%}
{%- elif t in ['boolean', 'bool'] -%}{%- set k = 'boolean' -%}
{%- elif t == 'date' -%}{%- set k = 'date' -%}
{%- elif t in ['timestamp', 'timestamp_ntz', 'datetime'] -%}{%- set k = 'timestamp' -%}
{%- elif t in ['timestamptz', 'timestamp_tz'] -%}{%- set k = 'timestamptz' -%}
{%- elif t in ['json', 'jsonb', 'variant'] -%}{%- set k = 'json' -%}
{%- elif t == 'interval' -%}{%- set k = 'interval' -%}
{%- elif t == 'uuid' -%}{%- set k = 'uuid' -%}
{%- else -%}
  {{ exceptions.raise_compiler_error("nexus.try_cast(): unsupported type '" ~ type ~ "'") }}
{%- endif -%}
{%- if target.type == 'postgres' -%}
  {%- if k == 'string' -%}cast({{ expression }} as text)
  {%- elif k == 'json' -%}{{ nexus.compat_fn('safe_jsonb') }}(cast({{ expression }} as text))
  {%- else -%}{{ nexus.compat_fn('safe_' ~ k) }}(cast({{ expression }} as text))
  {%- endif -%}
{%- elif target.type == 'bigquery' -%}
  {%- set bq = {'string': 'string', 'integer': 'int64', 'bigint': 'int64', 'double': 'float64',
                'numeric': 'numeric', 'boolean': 'bool', 'date': 'date', 'timestamp': 'timestamp',
                'timestamptz': 'timestamp', 'json': 'json', 'interval': 'interval'} -%}
  {%- if k == 'json' -%}safe.parse_json(cast({{ expression }} as string))
  {%- else -%}safe_cast({{ expression }} as {{ bq[k] }})
  {%- endif -%}
{%- elif target.type == 'snowflake' -%}
  {%- set sf = {'string': 'string', 'integer': 'integer', 'bigint': 'bigint', 'double': 'double',
                'numeric': 'number(38, 9)', 'boolean': 'boolean', 'date': 'date',
                'timestamp': 'timestamp_ntz', 'timestamptz': 'timestamp_tz'} -%}
  {%- if k == 'json' -%}try_parse_json(cast({{ expression }} as string))
  {%- elif k == 'interval' -%}
    {{ exceptions.raise_compiler_error("nexus.try_cast(): 'interval' is not supported on snowflake; use nexus.interval_cast(col, try=true)") }}
  {%- else -%}try_cast(cast({{ expression }} as string) as {{ sf[k] }})
  {%- endif -%}
{%- elif target.type == 'duckdb' -%}
  {%- set dk = {'string': 'varchar', 'integer': 'integer', 'bigint': 'bigint', 'double': 'double',
                'numeric': 'decimal(38, 9)', 'boolean': 'boolean', 'date': 'date',
                'timestamp': 'timestamp', 'timestamptz': 'timestamptz', 'json': 'json',
                'interval': 'interval', 'uuid': 'uuid'} -%}
  try_cast({{ expression }} as {{ dk[k] }})
{%- else -%}
  {{ exceptions.raise_compiler_error("nexus.try_cast() does not support target.type='" ~ target.type ~ "' yet") }}
{%- endif -%}
{%- endmacro %}


{# ── count(distinct x) over (partition by ...) ───────────────────────────

   Postgres does not implement DISTINCT inside a window aggregate
   ("DISTINCT is not implemented for window functions"). The standard
   rewrite: the number of distinct values in a partition is the dense rank
   of the largest one, i.e. dense_rank ascending + dense_rank descending - 1
   on any row. dense_rank counts NULL as a value and count(distinct) does
   not, so one is subtracted when the partition contains a NULL.

   Postgres only -- the other adapters keep `count(distinct x) over (...)`.
#}
{% macro pg_count_distinct_over(expression, partition_by) -%}
(
      dense_rank() over (partition by {{ partition_by }} order by {{ expression }} asc)
      + dense_rank() over (partition by {{ partition_by }} order by {{ expression }} desc)
      - 1
      - max(case when {{ expression }} is null then 1 else 0 end) over (partition by {{ partition_by }})
    )
{%- endmacro %}
