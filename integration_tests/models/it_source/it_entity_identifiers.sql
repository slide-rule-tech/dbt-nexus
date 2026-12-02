{{ config(materialized='table') }}

-- The source final over the simulated-clock base (it_base_identifier_rows).
-- A table (not incremental!) on purpose: it is rebuilt in full every run,
-- and the package's incremental models read it from the run's cutoff.
select
    entity_identifier_id,
    event_id,
    edge_id,
    entity_type,
    identifier_type,
    identifier_value,
    role,
    source,
    occurred_at,
    _ingested_at
from {{ ref('it_base_identifier_rows') }}
