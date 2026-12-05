{# Postgres-only helpers for the Gmail intermediate models (EXPERIMENTAL).

   Each one reproduces what BigQuery returns for the expression the model
   carries on the other adapters, where a word-for-word Postgres translation
   would silently return something else. They are only ever called from a
   `target.type == 'postgres'` arm. Plain inline SQL: no compat functions. #}


{# BigQuery's TRIM(x): strips every Unicode whitespace character. Postgres's
   trim() strips only the space. #}
{% macro pg_bq_trim(expression) -%}
btrim({{ expression }}, E' \t\n\r\u000B\u000C\u0085                 　')
{%- endmacro %}


{# CAST(timestamp AS STRING) as BigQuery prints it, in UTC whatever the
   session's TimeZone is: '2026-01-05 16:00:00+00', with the fraction only
   when there is one, as 3 digits when the microseconds end in 000 and 6
   otherwise. (Postgres's own ::text follows the session zone and trims the
   fraction digit by digit: '.12' where BigQuery has '.120'.) Matters wherever
   the text is kept or hashed -- a trait value, a column of an id. #}
{% macro pg_bq_timestamp_text(expression) -%}
(regexp_replace(
        to_char(({{ expression }}) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US'),
        '(\.000000|000)$', ''
    ) || '+00')
{%- endmacro %}
