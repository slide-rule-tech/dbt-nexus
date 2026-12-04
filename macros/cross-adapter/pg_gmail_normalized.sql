{#
  Postgres-only helpers for the gmail base / normalized models
  (models/sources/gmail/base, models/sources/gmail/normalized). Each one is
  called only from a `target.type == 'postgres'` arm, so nothing here can
  change what the other adapters compile.

  They exist because the gmail models were written in BigQuery SQL and a
  word-for-word translation gives DIFFERENT ANSWERS on Postgres, not errors:

    trim()            strips every Unicode whitespace on BigQuery, only the
                      space on Postgres. A folded header ("a@b.com,\r\n
                      c@d.com") leaves "\r\n c@d.com", which then fails the
                      email pattern and silently loses the participant.
    \s in a regex     ASCII whitespace on BigQuery (RE2), locale whitespace
                      on Postgres.
    \b in a regex     word boundary on BigQuery, BACKSPACE on Postgres (\y).
    ORDER BY text     code-point order on BigQuery, the database collation on
                      Postgres (en_US ignores punctuation at the first level,
                      so "a-b.com" and "ab.com" swap) -> collate "C".
    NULLs in ORDER BY first when ascending on BigQuery, last on Postgres.
    TO_JSON_STRING    compact (`["A","B"]`); jsonb::text adds spaces.
    naive timestamps  UTC on BigQuery, the SESSION time zone on Postgres.

  All of it is inline SQL: no compat-schema functions, so a relation built
  from these depends on nothing but its inputs.
#}


{# Every character BigQuery's TRIM() strips when given no character set. #}
{% macro pg_gmail_whitespace() -%}
E' \t\n\r\u000B\u000C\u0085\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000'
{%- endmacro %}

{# BigQuery TRIM(x). #}
{% macro pg_gmail_trim(expr) -%}
btrim({{ expr }}, {{ nexus.pg_gmail_whitespace() }})
{%- endmacro %}


{# JSON_EXTRACT_SCALAR(json, '$.key') on a jsonb: the scalar as text; NULL
   for an object, an array or JSON null (a bare ->> would return the
   object's text). #}
{% macro pg_gmail_json_scalar(json_expr, key) -%}
(case when jsonb_typeof(({{ json_expr }}) -> '{{ key }}') in ('string', 'number', 'boolean') then ({{ json_expr }}) ->> '{{ key }}' end)
{%- endmacro %}


{# The first header named `header_name` (any casing) in a Gmail record's
   `headers` array of {name, value}; NULL when absent or when `headers` is
   not an array. The Postgres form of nexus.gmail_header_value(). #}
{% macro pg_gmail_header(raw_record_expr, header_name) -%}
(
    select _h.header ->> 'value'
    from jsonb_array_elements(
        case when jsonb_typeof(({{ raw_record_expr }}) -> 'headers') = 'array'
            then ({{ raw_record_expr }}) -> 'headers' else '[]'::jsonb end
    ) with ordinality as _h(header, ord)
    where lower(_h.header ->> 'name') = '{{ header_name | lower }}'
    order by _h.ord
    limit 1
)
{%- endmacro %}


{# Text -> timestamptz, NULL when it is not a timestamp. Text with no zone
   is UTC (as on BigQuery), never the session's TimeZone. #}
{% macro pg_gmail_timestamptz(text_expr) -%}
(case
    when not pg_input_is_valid(({{ text_expr }})::text, 'timestamptz') then null
    when ({{ text_expr }})::text ~ '\d{1,2}:\d{2}(:\d{2}(\.\d+)?)?\s*(Z|z|[+-]\d{1,2}(:?\d{2})?|\s+[A-Za-z_]+(/[A-Za-z_]+)*)\s*$'
        then ({{ text_expr }})::text::timestamptz
    else ({{ text_expr }})::text::timestamp at time zone 'UTC'
end)
{%- endmacro %}


{# Milliseconds since the epoch (text or number) -> timestamptz, exactly:
   BigQuery's TIMESTAMP_MILLIS(CAST(x AS INT64)). #}
{% macro pg_gmail_timestamp_millis(expr) -%}
(timestamptz '1970-01-01 00:00:00+00' + (({{ expr }})::bigint) * interval '1 millisecond')
{%- endmacro %}


{# nexus.parse_gmail_email() on Postgres: the address inside <...>, else the
   trimmed value. #}
{% macro pg_gmail_parse_email(expr) -%}
(case
    when {{ nexus.pg_gmail_trim(expr) }} like '%<%' and {{ nexus.pg_gmail_trim(expr) }} like '%>%'
        then substring({{ nexus.pg_gmail_trim(expr) }} from '<([^>]+)>')
    else {{ nexus.pg_gmail_trim(expr) }}
end)
{%- endmacro %}

{# nexus.extract_gmail_name() on Postgres: the display name before <...>. #}
{% macro pg_gmail_extract_name(expr) -%}
(case
    when {{ nexus.pg_gmail_trim(expr) }} like '%<%' and {{ nexus.pg_gmail_trim(expr) }} like '%>%'
        then {{ nexus.pg_gmail_trim("substring(" ~ nexus.pg_gmail_trim(expr) ~ " from '^([^<]+)<')") }}
    else null
end)
{%- endmacro %}

{# nexus.validate_and_normalize_email() with BigQuery's TRIM: lower, trim,
   validate against the same conservative pattern, drop dots in the local
   part for gmail.com / googlemail.com; NULL when invalid. #}
{% macro pg_gmail_normalize_email(expr) -%}
{%- set e = 'lower(' ~ nexus.pg_gmail_trim(expr) ~ ')' -%}
(case
    when {{ expr }} is null then null
    when not ({{ e }} ~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$') then null
    when (string_to_array({{ e }}, '@'))[2] in ('gmail.com', 'googlemail.com')
        then replace((string_to_array({{ e }}, '@'))[1], '.', '') || '@' || (string_to_array({{ e }}, '@'))[2]
    else {{ e }}
end)
{%- endmacro %}


{# nexus.html_decode() on Postgres. The patterns are literals, so replace()
   is the same substitution, in the same order. #}
{% macro pg_gmail_html_decode(expr) -%}
replace(replace(replace(replace(replace(replace(replace(
    coalesce({{ expr }}, ''),
    '&#39;', ''''), '&apos;', ''''), '&quot;', '"'), '&amp;', '&'), '&lt;', '<'), '&gt;', '>'), '&#160;', ' ')
{%- endmacro %}


{# nexus.gmail_bounce_smtp_status() / gmail_bounce_is_permanent() on
   Postgres: the same patterns with \y for the word boundary. See
   macros/helpers/gmail_bounce_classification.sql for the reasoning. #}
{% macro pg_gmail_bounce_smtp_status(snippet_expr) -%}
substring({{ snippet_expr }} from '\y(5\.\d{1,3}\.\d{1,3})\y')
{%- endmacro %}

{% macro pg_gmail_bounce_is_permanent(snippet_expr) -%}
{%- set s = 'coalesce(' ~ snippet_expr ~ ", '')" -%}
(
    (
        lower({{ s }}) ~ 'address not found'
        or lower({{ s }}) ~ 'this is a permanent error|permanent failure'
        or {{ s }} ~ '\y5\.\d{1,3}\.\d{1,3}\y'
    )
    and not (
        lower({{ s }}) ~ 'delivery incomplete|temporar|will keep trying|message delayed|message blocked|recipient address rejected|did not accept our request|may not have permission to post|over quota|quota exceeded|mailbox is full'
        or {{ s }} ~ '\y4\.\d{1,3}\.\d{1,3}\y'
    )
)
{%- endmacro %}


{# A jsonb array of strings as BigQuery's TO_JSON_STRING prints it: compact,
   `["A","B"]`, `[]` when empty or not an array. #}
{% macro pg_gmail_json_array_text(jsonb_expr) -%}
coalesce((
    select '[' || string_agg(to_json(_e.v)::text, ',' order by _e.ord) || ']'
    from jsonb_array_elements_text(
        case when jsonb_typeof({{ jsonb_expr }}) = 'array' then {{ jsonb_expr }} else '[]'::jsonb end
    ) with ordinality as _e(v, ord)
), '[]')
{%- endmacro %}


{# The distinct roles in a text[] of roles, in the package's fixed order, as
   a jsonb array. #}
{% macro pg_gmail_ordered_roles(roles_array_expr) -%}
coalesce((
    select jsonb_agg(_r.role order by
        case _r.role
            when 'sender' then 1
            when 'recipient' then 2
            when 'cced' then 3
            when 'bcced' then 4
            when 'failed_recipient' then 5
        end nulls first)
    from (select distinct unnest({{ roles_array_expr }}) as role) as _r
), '[]'::jsonb)
{%- endmacro %}


{# `expr` of the first row in `order_by` within the group: BigQuery's
   ARRAY_AGG(expr ORDER BY ... LIMIT 1)[OFFSET(0)]. Give `order_by` with
   explicit NULLS FIRST / LAST (BigQuery: first ascending, last descending). #}
{% macro pg_gmail_first(expr, order_by) -%}
(array_agg({{ expr }} order by {{ order_by }}))[1]
{%- endmacro %}


{# Aggregate: the distinct strings across a group's jsonb arrays, sorted by
   code point, as one jsonb array (`[]` when there are none). BigQuery's
   ARRAY(SELECT DISTINCT x FROM UNNEST(ARRAY_CONCAT_AGG(arr)) x ORDER BY x).
   Takes a jsonb_agg() of the arrays, so call it one level above the
   GROUP BY: pg_gmail_distinct_strings('label_id_arrays'). #}
{% macro pg_gmail_distinct_strings(jsonb_array_of_arrays_expr) -%}
coalesce((
    select jsonb_agg(_d.v order by _d.v)
    from (
        select distinct (_x.v collate "C") as v
        from jsonb_array_elements({{ jsonb_array_of_arrays_expr }}) as _a(arr)
        cross join lateral jsonb_array_elements_text(
            case when jsonb_typeof(_a.arr) = 'array' then _a.arr else '[]'::jsonb end
        ) as _x(v)
    ) as _d
), '[]'::jsonb)
{%- endmacro %}

{# The same flattening for role arrays, kept as text[] for
   pg_gmail_ordered_roles(). #}
{% macro pg_gmail_flatten_text(jsonb_array_of_arrays_expr) -%}
array(
    select _x.v
    from jsonb_array_elements({{ jsonb_array_of_arrays_expr }}) as _a(arr)
    cross join lateral jsonb_array_elements_text(
        case when jsonb_typeof(_a.arr) = 'array' then _a.arr else '[]'::jsonb end
    ) as _x(v)
)
{%- endmacro %}
