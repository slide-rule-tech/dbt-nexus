{{ config(
    enabled=var('nexus', {}).get('sources', {}).get('gmail', {}).get('enabled', false),
    materialized='view',
    tags=['gmail', 'base']
) }}

{% if target.type == 'postgres' %}
-- Postgres arm. Deduplicated base layer: one row per Gmail message id, the
-- most recent ingestion. DISTINCT ON is Postgres's QUALIFY row_number() = 1;
-- NULLs sort last under DESC, as on BigQuery.
SELECT DISTINCT ON ({{ nexus.pg_gmail_json_scalar('_raw_record', 'id') }})
    _ingested_at,
    _connection_id,
    _stream_id,
    _raw_record,
    _sync_id,
    _account,
    _sync_metadata
FROM {{ ref('gmail_messages_base') }}
WHERE {{ nexus.pg_gmail_json_scalar('_raw_record', 'id') }} IS NOT NULL
ORDER BY {{ nexus.pg_gmail_json_scalar('_raw_record', 'id') }}, _ingested_at DESC NULLS LAST
{% else %}
-- Deduplicated base layer: Deduplicates messages based on Gmail message ID
-- Keeps the most recent ingestion when the same message appears multiple times
WITH source_data AS (
    SELECT 
        *,
        JSON_EXTRACT_SCALAR(_raw_record, '$.id') as gmail_message_id
    FROM {{ ref('gmail_messages_base') }}
    WHERE JSON_EXTRACT_SCALAR(_raw_record, '$.id') IS NOT NULL
),

deduplicated AS (
    SELECT
        {% if target.type == 'duckdb' %}* EXCLUDE(gmail_message_id){% else %}* EXCEPT(gmail_message_id){% endif %},
        ROW_NUMBER() OVER (
            PARTITION BY gmail_message_id
            ORDER BY _ingested_at DESC
        ) as rn
    FROM source_data
)

SELECT 
    _ingested_at,
    _connection_id,
    _stream_id,
    _raw_record,
    _sync_id,
    _account,
    _sync_metadata
FROM deduplicated
WHERE rn = 1
{% endif %}
