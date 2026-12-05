{% macro common_touchpoint_fields(return_empty=false) %}
    {% if return_empty %}
{% if target.type == 'postgres' %}
        CAST(NULL AS text) AS touchpoint_id,
        CAST(NULL AS text) AS touchpoint_event_id,
        CAST(NULL AS timestamptz) AS occurred_at,
        CAST(NULL AS text) AS touchpoint_type,
        CAST(NULL AS text) AS source,
        CAST(NULL AS text) AS attribution_deduplication_key
{% else %}
        CAST(NULL AS STRING) AS touchpoint_id,
        CAST(NULL AS STRING) AS touchpoint_event_id,
        CAST(NULL AS TIMESTAMP) AS occurred_at,
        CAST(NULL AS STRING) AS touchpoint_type,
        CAST(NULL AS STRING) AS source,
        CAST(NULL AS STRING) AS attribution_deduplication_key
{% endif %}
    {% else %}
        -- Touchpoint identification
        {% if target.type == 'postgres' %}{#- Postgres: the instant is written out in UTC before it is hashed. A bare timestamptz::text follows the SESSION's TimeZone, so the same row would get a different id from a session that is not UTC. In UTC this is exactly the text Postgres (and BigQuery) print: 'YYYY-MM-DD HH:MM:SS[.f]+00'. -#}{{ create_nexus_id('touchpoint', ['touchpoint_event_id', "((occurred_at at time zone 'UTC')::text || '+00')"]) }}{% else %}{{ create_nexus_id('touchpoint', ['touchpoint_event_id', 'occurred_at']) }}{% endif %} AS touchpoint_id,
        -- Event reference
        touchpoint_event_id,
        -- Timestamp
        occurred_at,
        -- Touchpoint classification
        touchpoint_type,
        -- Source system
        source,
        attribution_deduplication_key
    {% endif %}
{% endmacro %}
