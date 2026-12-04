{{ config(materialized='table', tags=['monitoring']) }}

{% set relations_to_union = [] %}
{% set nexus_config = var('nexus', {}) %}
{% set anomalies_config = nexus_config.get('anomalies', {}) %}

{% for monitor_name, monitor_config in anomalies_config.items() %}
    {% if monitor_config.get('enabled', false) %}
        {% do relations_to_union.append(ref('anomalies_' ~ monitor_name)) %}
    {% endif %}
{% endfor %}

{% if relations_to_union %}
    {{ dbt_utils.union_relations(relations=relations_to_union) }}
{% else %}
SELECT
    {% if target.type == 'bigquery' %}
    cast(null as {{ nexus.string_type() }}) as detection_id,
    cast(null as {{ nexus.string_type() }}) as monitor_name,
    cast(null as timestamp) as detected_at,
    cast(null as {{ nexus.string_type() }}) as dimension_key,
    cast(null as timestamp) as occurred_at,
    cast(null as {{ nexus.string_type() }}) as granularity,
    cast(null as json) as dimensions,
    cast(null as json) as measures,
    cast(null as json) as z_scores,
    cast(null as float64) as max_abs_z
    {% elif target.type == 'postgres' %}
    cast(null as text) as detection_id,
    cast(null as text) as monitor_name,
    cast(null as timestamptz) as detected_at,
    cast(null as text) as dimension_key,
    cast(null as timestamptz) as occurred_at,
    cast(null as text) as granularity,
    cast(null as jsonb) as dimensions,
    cast(null as jsonb) as measures,
    cast(null as jsonb) as z_scores,
    cast(null as double precision) as max_abs_z
    {% elif target.type == 'snowflake' %}
    cast(null as varchar) as detection_id,
    cast(null as varchar) as monitor_name,
    cast(null as timestamp) as detected_at,
    cast(null as varchar) as dimension_key,
    cast(null as timestamp) as occurred_at,
    cast(null as varchar) as granularity,
    parse_json('{}') as dimensions,
    parse_json('{}') as measures,
    parse_json('{}') as z_scores,
    cast(null as number) as max_abs_z
    {% else %}
    cast(null as varchar) as detection_id,
    cast(null as varchar) as monitor_name,
    cast(null as timestamp) as detected_at,
    cast(null as varchar) as dimension_key,
    cast(null as timestamp) as occurred_at,
    cast(null as varchar) as granularity,
    cast(null as json) as dimensions,
    cast(null as json) as measures,
    cast(null as json) as z_scores,
    cast(null as number) as max_abs_z
    {% endif %}
FROM (SELECT 1 AS _nexus_empty_stub) AS _nexus_empty
WHERE 1 = 0
{% endif %}
