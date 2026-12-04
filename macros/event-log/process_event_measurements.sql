{% macro process_event_measurements() %}
    {# Collect relations to union - sources provide event_measurements #}
    {% set relations_to_union = [] %}
    
    {# Support both new unified config and legacy list config #}
    {% set nexus_config = var('nexus', {}) %}
    {% set sources_config = nexus_config.get('sources', {}) %}
    
    {# New unified config pattern (nexus.sources dict) #}
    {% if sources_config %}
        {% for source_name, source_config in sources_config.items() %}
            {% if source_config.get('enabled') and source_config.get('measurements') %}
                {% do relations_to_union.append(ref(source_name ~ '_event_measurements')) %}
            {% endif %}
        {% endfor %}
    {# Legacy config pattern (sources list) - backward compatibility #}
    {% elif var('sources', none) %}
        {% for source in var('sources') %}
            {% if source.get('measurements') %}
                {% do relations_to_union.append(ref(source.name ~ '_event_measurements')) %}
            {% endif %}
        {% endfor %}
    {% endif %}

    {% if relations_to_union %}
        {{ nexus.nexus_incremental_require_ingested_at(relations_to_union, 'nexus_event_measurements') }}
        with unioned as (
            {{ dbt_utils.union_relations(
                relations=relations_to_union
            ) }}
        ),

        standardized as (
            -- Standardize dimension fields to lowercase for cross-source consistency
            select
                event_measurement_id,
                event_id,
                lower(measurement_name) as measurement_name,
                value,
                lower(value_unit) as value_unit,
                occurred_at,
                lower(source) as source,
                _ingested_at
            from unioned
        )

        select{% if target.type == 'postgres' and is_incremental() %} {{ nexus.distinct_on('event_measurement_id') }}{% endif %}
            event_measurement_id,
            event_id,
            measurement_name,
            value,
            value_unit,
            occurred_at,
            source,
            _ingested_at
        from standardized
        {% if is_incremental() %}
        where _ingested_at > {{ nexus.nexus_incremental_watermark_literal('_ingested_at') }}
        {% if target.type == 'postgres' %}{{ nexus.first_row_order_by('event_measurement_id', '_ingested_at desc') }}{% else %}qualify row_number() over (partition by event_measurement_id order by _ingested_at desc) = 1{% endif %}
        {% endif %}
    {% else %}
        {# Return empty result if no relations found #}
        {# FROM (SELECT 1) provides a row source — BigQuery requires FROM for WHERE #}
        select 
            cast(null as {{ nexus.string_type() }}) as event_measurement_id,
            cast(null as {{ nexus.string_type() }}) as event_id,
            cast(null as {{ nexus.string_type() }}) as measurement_name,
            cast(null as {{ dbt.type_float() }}) as value,
            cast(null as {{ nexus.string_type() }}) as value_unit,
            cast(null as {{ nexus.timestamp_type() }}) as occurred_at,
            cast(null as {{ nexus.string_type() }}) as source,
            cast(null as {{ nexus.timestamp_type() }}) as _ingested_at
        from (select 1)
        where 1=0
    {% endif %}
{% endmacro %}
