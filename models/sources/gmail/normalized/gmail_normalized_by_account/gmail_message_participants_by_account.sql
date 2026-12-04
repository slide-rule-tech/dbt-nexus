{{ config(
    enabled=var('nexus', {}).get('sources', {}).get('gmail', {}).get('enabled', false),
    materialized=nexus.nexus_incremental_materialization(),
    partition_by=nexus.nexus_bq_partition_by('_ingested_at', granularity='month'),
    cluster_by=nexus.nexus_cluster_by(['gmail_message_id']),
    unique_key=['gmail_message_id', '_account', 'email', 'role'],
    on_schema_change='append_new_columns',
    tags=['gmail', 'normalized', 'by_account']
) }}

{{ nexus.nexus_incremental_upgrade_guard(['_ingested_at', 'gmail_message_id']) }}

{% if target.type == 'postgres' %}
-- Postgres arm. Same steps as the other adapters' arm below: read the five
-- address headers of each message, split the lists, parse and normalize
-- every address, keep one row per (message, account, email, role). The
-- pg_gmail_* helpers (macros/cross-adapter/pg_gmail_normalized.sql) keep
-- BigQuery's meaning where Postgres differs silently -- above all TRIM,
-- which must strip the "\r\n " of a folded header or the address after it
-- fails validation and the participant is lost.
WITH source_data AS (
    SELECT
        {{ nexus.pg_gmail_json_scalar('_raw_record', 'id') }} as gmail_message_id,
        {{ nexus.pg_gmail_timestamp_millis(nexus.pg_gmail_json_scalar('_raw_record', 'internalDate')) }} as sent_at,
        _ingested_at,
        _account,
        _raw_record
    FROM {{ ref('gmail_messages_base_dedupped') }}
    WHERE {{ nexus.pg_gmail_json_scalar('_raw_record', 'id') }} IS NOT NULL
    {% if is_incremental() %}
    AND _ingested_at > {{ nexus.nexus_incremental_watermark_literal('_ingested_at') }}
    {% endif %}
),

-- Extract headers (from, to, cc, bcc, x-failed-recipients)
headers_extracted AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        {{ nexus.pg_gmail_header('_raw_record', 'from') }} as from_header,
        {{ nexus.pg_gmail_header('_raw_record', 'to') }} as to_header,
        {{ nexus.pg_gmail_header('_raw_record', 'cc') }} as cc_header,
        {{ nexus.pg_gmail_header('_raw_record', 'bcc') }} as bcc_header,
        {{ nexus.pg_gmail_header('_raw_record', 'x-failed-recipients') }} as x_failed_recipients_header
    FROM source_data
),

-- One row per address as written: the sender whole, each list header split
-- on commas. `position` keeps the order the header was written in.
participants_raw AS (
    SELECT
        gmail_message_id, sent_at, _ingested_at, _account,
        from_header as participant_raw,
        'sender' as role,
        1 as role_rank,
        1::bigint as position
    FROM headers_extracted
    WHERE from_header IS NOT NULL

    {% for header, role in [('to_header', 'recipient'), ('cc_header', 'cced'), ('bcc_header', 'bcced'), ('x_failed_recipients_header', 'failed_recipient')] %}
    UNION ALL

    SELECT
        h.gmail_message_id, h.sent_at, h._ingested_at, h._account,
        {{ nexus.pg_gmail_trim('r.recipient') }} as participant_raw,
        '{{ role }}' as role,
        {{ loop.index + 1 }} as role_rank,
        r.position
    FROM headers_extracted h
    CROSS JOIN LATERAL unnest(string_to_array(h.{{ header }}, ',')) WITH ORDINALITY AS r(recipient, position)
    WHERE h.{{ header }} IS NOT NULL
      AND {{ nexus.pg_gmail_trim('r.recipient') }} != ''
    {% endfor %}
),

participants_parsed AS (
    SELECT
        *,
        {{ nexus.pg_gmail_parse_email('participant_raw') }} as parsed_email,
        {{ nexus.pg_gmail_extract_name('participant_raw') }} as participant_name
    FROM participants_raw
),

participants_combined AS (
    SELECT
        *,
        {{ nexus.pg_gmail_normalize_email('parsed_email') }} as normalized_email
    FROM participants_parsed
)

-- Per-account deduplication: the same gmail_message_id, email and role can
-- appear more than once (several ingestions; an address written twice in one
-- header). Keep the most recent ingestion; among equals, the first written.
SELECT DISTINCT ON (gmail_message_id, _account, normalized_email, role)
    gmail_message_id,
    participant_raw,
    {{ nexus.pg_gmail_trim("regexp_replace(regexp_replace(participant_name, '^[''\"]+', ''), '[''\"]+$', '')") }} as name,
    normalized_email as email,
    (string_to_array(normalized_email, '@'))[2] as domain,
    role,
    sent_at,
    _ingested_at,
    _account
FROM participants_combined
WHERE normalized_email IS NOT NULL
ORDER BY
    gmail_message_id, _account, normalized_email, role,
    _ingested_at DESC NULLS LAST, sent_at DESC NULLS LAST, position
{% else %}
-- Per-account normalized participants: Extract, parse, and normalize all participants (senders and recipients) from Gmail messages
-- Creates one row per participant per message, with role indicating "sender", "recipient", "cced", "bcced",
-- or "failed_recipient" (the address a delivery status notification says could not be reached)
-- Uses gmail_message_id (per-account) instead of message_id_header (cross-account)
WITH source_data AS (
    SELECT
        JSON_EXTRACT_SCALAR(_raw_record, '$.id') as gmail_message_id,
        TIMESTAMP_MILLIS(CAST(JSON_EXTRACT_SCALAR(_raw_record, '$.internalDate') AS INT64)) as sent_at,
        _ingested_at,
        _account,
        _raw_record
    FROM {{ ref('gmail_messages_base_dedupped') }}
    WHERE JSON_EXTRACT_SCALAR(_raw_record, '$.id') IS NOT NULL
    {% if is_incremental() %}
    AND _ingested_at > {{ nexus.nexus_incremental_watermark_literal('_ingested_at') }}
    {% endif %}
),

-- Extract headers (message-id, from, to, cc, bcc)
headers_extracted AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        (SELECT JSON_EXTRACT_SCALAR(header, '$.value') FROM {% if target.type == 'duckdb' %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as t(header){% else %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as header{% endif %}
         WHERE LOWER(JSON_EXTRACT_SCALAR(header, '$.name')) = 'message-id'
         LIMIT 1) as message_id_header,
        (SELECT JSON_EXTRACT_SCALAR(header, '$.value') FROM {% if target.type == 'duckdb' %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as t(header){% else %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as header{% endif %}
         WHERE LOWER(JSON_EXTRACT_SCALAR(header, '$.name')) = 'from'
         LIMIT 1) as from_header,
        (SELECT JSON_EXTRACT_SCALAR(header, '$.value') FROM {% if target.type == 'duckdb' %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as t(header){% else %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as header{% endif %}
         WHERE LOWER(JSON_EXTRACT_SCALAR(header, '$.name')) = 'to'
         LIMIT 1) as to_header,
        (SELECT JSON_EXTRACT_SCALAR(header, '$.value') FROM {% if target.type == 'duckdb' %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as t(header){% else %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as header{% endif %}
         WHERE LOWER(JSON_EXTRACT_SCALAR(header, '$.name')) = 'cc'
         LIMIT 1) as cc_header,
        (SELECT JSON_EXTRACT_SCALAR(header, '$.value') FROM {% if target.type == 'duckdb' %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as t(header){% else %}UNNEST(JSON_EXTRACT_ARRAY(_raw_record, '$.headers')) as header{% endif %}
         WHERE LOWER(JSON_EXTRACT_SCALAR(header, '$.name')) = 'bcc'
         LIMIT 1) as bcc_header,
        {{ nexus.gmail_header_value('_raw_record', 'x-failed-recipients') }} as x_failed_recipients_header
    FROM source_data
),

-- Extract and normalize senders (from "from" header)
senders_raw AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        from_header as participant_raw,
        {{ nexus.parse_gmail_email('from_header') }} as parsed_email,
        {{ nexus.extract_gmail_name('from_header') }} as participant_name
    FROM headers_extracted
    WHERE from_header IS NOT NULL
),

senders_normalized AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        {{ nexus.validate_and_normalize_email('parsed_email') }} as normalized_email,
        'sender' as role
    FROM senders_raw
    WHERE {{ nexus.validate_and_normalize_email('parsed_email') }} IS NOT NULL
),

-- Extract and normalize "to" recipients
to_recipients_parsed AS (
    SELECT
        h.gmail_message_id,
        h.sent_at,
        h._ingested_at,
        h._account,
        TRIM(recipient) as participant_raw,
        {{ nexus.parse_gmail_email('TRIM(recipient)') }} as parsed_email,
        {{ nexus.extract_gmail_name('TRIM(recipient)') }} as participant_name
    FROM headers_extracted h,
    UNNEST(SPLIT(COALESCE(h.to_header, ''), ',')) as {% if target.type == 'duckdb' %}t(recipient){% else %}recipient{% endif %}
    WHERE h.to_header IS NOT NULL
    AND TRIM(recipient) != ''
),

to_recipients_normalized AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        {{ nexus.validate_and_normalize_email('parsed_email') }} as normalized_email,
        'recipient' as role
    FROM to_recipients_parsed
    WHERE {{ nexus.validate_and_normalize_email('parsed_email') }} IS NOT NULL
),

-- Extract and normalize "cc" recipients
cc_recipients_parsed AS (
    SELECT
        h.gmail_message_id,
        h.sent_at,
        h._ingested_at,
        h._account,
        TRIM(recipient) as participant_raw,
        {{ nexus.parse_gmail_email('TRIM(recipient)') }} as parsed_email,
        {{ nexus.extract_gmail_name('TRIM(recipient)') }} as participant_name
    FROM headers_extracted h,
    UNNEST(SPLIT(COALESCE(h.cc_header, ''), ',')) as {% if target.type == 'duckdb' %}t(recipient){% else %}recipient{% endif %}
    WHERE h.cc_header IS NOT NULL
    AND TRIM(recipient) != ''
),

cc_recipients_normalized AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        {{ nexus.validate_and_normalize_email('parsed_email') }} as normalized_email,
        'cced' as role
    FROM cc_recipients_parsed
    WHERE {{ nexus.validate_and_normalize_email('parsed_email') }} IS NOT NULL
),

-- Extract and normalize "bcc" recipients
bcc_recipients_parsed AS (
    SELECT
        h.gmail_message_id,
        h.sent_at,
        h._ingested_at,
        h._account,
        TRIM(recipient) as participant_raw,
        {{ nexus.parse_gmail_email('TRIM(recipient)') }} as parsed_email,
        {{ nexus.extract_gmail_name('TRIM(recipient)') }} as participant_name
    FROM headers_extracted h,
    UNNEST(SPLIT(COALESCE(h.bcc_header, ''), ',')) as {% if target.type == 'duckdb' %}t(recipient){% else %}recipient{% endif %}
    WHERE h.bcc_header IS NOT NULL
    AND TRIM(recipient) != ''
),

bcc_recipients_normalized AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        {{ nexus.validate_and_normalize_email('parsed_email') }} as normalized_email,
        'bcced' as role
    FROM bcc_recipients_parsed
    WHERE {{ nexus.validate_and_normalize_email('parsed_email') }} IS NOT NULL
),

-- Extract and normalize failed recipients (from "X-Failed-Recipients")
--
-- A delivery status notification (DSN) is a message FROM mailer-daemon TO one
-- of our mailboxes, so From/To/Cc only ever name the mail system and the
-- mailbox that was told. The address that actually bounced is in
-- X-Failed-Recipients — a comma-separated address list per RFC (Gmail sends
-- one DSN per failed recipient in practice, but do not rely on that). Putting
-- it on the event as a participant with its own role is what lets the
-- identifier / trait / relationship models treat it like any other person.
failed_recipients_parsed AS (
    SELECT
        h.gmail_message_id,
        h.sent_at,
        h._ingested_at,
        h._account,
        TRIM(recipient) as participant_raw,
        {{ nexus.parse_gmail_email('TRIM(recipient)') }} as parsed_email,
        {{ nexus.extract_gmail_name('TRIM(recipient)') }} as participant_name
    FROM headers_extracted h,
    UNNEST(SPLIT(COALESCE(h.x_failed_recipients_header, ''), ',')) as {% if target.type == 'duckdb' %}t(recipient){% else %}recipient{% endif %}
    WHERE h.x_failed_recipients_header IS NOT NULL
    AND TRIM(recipient) != ''
),

failed_recipients_normalized AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        {{ nexus.validate_and_normalize_email('parsed_email') }} as normalized_email,
        'failed_recipient' as role
    FROM failed_recipients_parsed
    WHERE {{ nexus.validate_and_normalize_email('parsed_email') }} IS NOT NULL
),

-- Union all participants (senders, recipients, failed recipients)
participants_combined AS (
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        normalized_email,
        role
    FROM senders_normalized
    
    UNION ALL
    
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        normalized_email,
        role
    FROM to_recipients_normalized
    
    UNION ALL
    
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        normalized_email,
        role
    FROM cc_recipients_normalized
    
    UNION ALL
    
    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        normalized_email,
        role
    FROM bcc_recipients_normalized

    UNION ALL

    SELECT
        gmail_message_id,
        sent_at,
        _ingested_at,
        _account,
        participant_raw,
        participant_name,
        parsed_email,
        normalized_email,
        role
    FROM failed_recipients_normalized
),

-- Per-account deduplication: same gmail_message_id, email, and role can appear multiple times
-- due to multiple ingestions. Keep the most recent ingestion.
final as (
SELECT 
    gmail_message_id,
    participant_raw,
    TRIM(
        REGEXP_REPLACE(
            REGEXP_REPLACE(participant_name, {% if target.type == 'bigquery' %}r'^[\'"]+'{% else %}'^[''"]+'{% endif %}, ''),
            {% if target.type == 'bigquery' %}r'[\'"]+$'{% else %}'[''"]+$'{% endif %},
            ''
        )
    ) as name,
    normalized_email as email,
    SPLIT(normalized_email, '@')[SAFE_OFFSET(1)] as domain,
    role,
    sent_at,
    _ingested_at,
    _account
FROM participants_combined
QUALIFY ROW_NUMBER() OVER (
    PARTITION BY gmail_message_id, _account, normalized_email, role 
    ORDER BY _ingested_at DESC, sent_at DESC
) = 1
ORDER BY gmail_message_id, 
    CASE role 
        WHEN 'sender' THEN 1
        WHEN 'recipient' THEN 2
        WHEN 'cced' THEN 3
        WHEN 'bcced' THEN 4
        WHEN 'failed_recipient' THEN 5
    END,
    email
)

select * from final
{% endif %}
