{{ config(
    enabled=var('nexus', {}).get('sources', {}).get('gmail', {}).get('enabled', false),
    materialized=nexus.nexus_incremental_materialization(),
    partition_by=nexus.nexus_bq_partition_by('_ingested_at', granularity='month'),
    cluster_by=nexus.nexus_cluster_by(['event_id']),
    unique_key='event_id',
    on_schema_change='append_new_columns',
    tags=['nexus', 'events', 'gmail']
) }}

{{ nexus.nexus_incremental_upgrade_guard(['_ingested_at', 'event_id']) }}

-- Union all event types using dbt_utils for column handling
-- Future: add gmail_label_events, gmail_thread_events
--
-- Incremental mode (nexus.incremental.enabled): append rows past this
-- model's own ingestion high-water mark; a re-synced message (same event_id,
-- new _ingested_at) merge-overwrites its previous row.
select {% if target.type == 'postgres' %}{% if is_incremental() %}distinct on (event_id) {% endif %}{% endif %}* from (
    {{ dbt_utils.union_relations(
        relations=[
            ref('gmail_message_events'),
            ref('gmail_thread_events')
        ]
    ) }}
) unioned
{{ nexus.nexus_incremental_source_filter() }}
{% if target.type == 'postgres' %}
{% if is_incremental() %}
order by event_id, _ingested_at desc nulls last
{% endif %}
{% else %}
{% if is_incremental() %}
qualify row_number() over (
    partition by event_id
    order by _ingested_at desc
) = 1
{% endif %}
{% endif %}
