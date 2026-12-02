{{ config(
    materialized='view',
    post_hook="{{ nexus.nexus_track_source_table('it') }}"
) }}

-- The simulated-clock BASE table. The entire scenario lives in the seed; this
-- view exposes only the slice "ingested" so far. The runner advances it_now
-- across dbt invocations to simulate batches arriving.
--
-- It plays the role of a source's raw base table, so it carries the
-- package's tracking hook: every run records what the base holds in
-- nexus_source_tables, which is where the incremental core takes its cutoff.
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
from {{ ref('it_identifier_rows') }}
where scenario = '{{ var("it_scenario") }}'
  and _ingested_at <= cast('{{ var("it_now") }}' as timestamp)
