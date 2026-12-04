{% macro create_identifier_edges(identifiers_table) %}

{% set nexus_config = var('nexus', {}) %}
{% set edge_quality = nexus_config.get('edge_quality', {}) %}
{% set critical_autofilter = edge_quality.get('critical_autofilter', false) %}
{% set critical_threshold = edge_quality.get('critical_threshold', 50) %}
{% set error_autofilter = edge_quality.get('error_autofilter', false) %}
{% set error_threshold = edge_quality.get('error_threshold', 20) %}

{# Retroactive edge autofiltering removes edges as connection counts grow,
   which breaks the monotonicity (edges only ever arrive) that incremental
   identity resolution depends on: removing edges can split components, and
   splits cannot be processed incrementally. Fail loudly rather than let the
   incremental graph silently diverge from a full refresh. #}
{% if nexus.nexus_incremental_enabled() and (critical_autofilter or error_autofilter) %}
  {{ exceptions.raise_compiler_error(
      "nexus: incremental identity resolution (nexus.incremental.enabled) is "
      ~ "incompatible with edge_quality autofiltering (critical_autofilter / "
      ~ "error_autofilter). Autofiltering retroactively removes edges, which "
      ~ "can split components -- splits require a full refresh. Disable "
      ~ "autofiltering or disable incremental mode."
  ) }}
{% endif %}

with unpivoted as (
  select * from {{ ref(identifiers_table) }}
  {% if is_incremental() %}
  -- Incremental mode: only identifier rows ingested after the high-water
  -- mark. Both endpoints of an edge come from the same event (same edge_id),
  -- so they always arrive in the same batch -- filtering the unpivoted rows
  -- filters whole edges, never half of one.
  where _ingested_at > {{ nexus.nexus_incremental_watermark_literal('_ingested_at') }}
  {% endif %}
),

raw_edges as (
  select
    a.edge_id,
    a.entity_type as entity_type_a,
    a.identifier_type as identifier_type_a,
    a.identifier_value as identifier_value_a,
    b.entity_type as entity_type_b,
    b.identifier_type as identifier_type_b,
    b.identifier_value as identifier_value_b,
    -- Both a and b share the same edge_id, so they have the same source
    coalesce(a.source, b.source) as source,
    -- Both sides come from the same event, so they share an ingestion batch
    coalesce(a._ingested_at, b._ingested_at) as _ingested_at,
    -- Create uniqueness hash for deduplication (includes entity_type to prevent collisions)
    {{ dbt_utils.generate_surrogate_key([
      'a.entity_type',
      'a.identifier_type', 
      'a.identifier_value',
      'b.entity_type',
      'b.identifier_type', 
      'b.identifier_value'
    ]) }} as edge_uniqueness_hash
  from unpivoted a
  join unpivoted b
    on a.edge_id = b.edge_id
    and (a.entity_type != b.entity_type 
         or a.identifier_type != b.identifier_type 
         or a.identifier_value != b.identifier_value)
),

deduplicated_edges as (
  select
    edge_id,
    entity_type_a,
    identifier_type_a,
    identifier_value_a,
    entity_type_b,
    identifier_type_b,
    identifier_value_b,
    source,
    _ingested_at,
    edge_uniqueness_hash,
    row_number() over (partition by edge_uniqueness_hash order by edge_uniqueness_hash{% if target.type == 'postgres' %}, _ingested_at asc nulls first, edge_id collate "C"{% endif %}) as rn
  from raw_edges
),

edges_with_connection_counts as (
  select
    de.*,
    -- Count connections for identifier_a (how many different identifier_value_b it connects to)
    {% if target.type == 'postgres' %}{{ nexus.pg_count_distinct_over('de.identifier_value_b', 'de.source, de.entity_type_a, de.identifier_type_a, de.identifier_value_a') }}{% else %}count(distinct de.identifier_value_b) over (
      partition by de.source, de.entity_type_a, de.identifier_type_a, de.identifier_value_a
    ){% endif %} as connections_a_per_source,
    -- Count connections for identifier_b (how many different identifier_value_a it connects to)
    {% if target.type == 'postgres' %}{{ nexus.pg_count_distinct_over('de.identifier_value_a', 'de.source, de.entity_type_b, de.identifier_type_b, de.identifier_value_b') }}{% else %}count(distinct de.identifier_value_a) over (
      partition by de.source, de.entity_type_b, de.identifier_type_b, de.identifier_value_b
    ){% endif %} as connections_b_per_source
  from deduplicated_edges de
  where de.rn = 1
),

edges_with_total_connection_counts as (
  select
    ewc.*,
    -- Total connections for identifier_a across all sources
    {% if target.type == 'postgres' %}{{ nexus.pg_count_distinct_over('ewc.identifier_value_b', 'ewc.entity_type_a, ewc.identifier_type_a, ewc.identifier_value_a') }}{% else %}count(distinct ewc.identifier_value_b) over (
      partition by ewc.entity_type_a, ewc.identifier_type_a, ewc.identifier_value_a
    ){% endif %} as connections_a_total,
    -- Total connections for identifier_b across all sources
    {% if target.type == 'postgres' %}{{ nexus.pg_count_distinct_over('ewc.identifier_value_a', 'ewc.entity_type_b, ewc.identifier_type_b, ewc.identifier_value_b') }}{% else %}count(distinct ewc.identifier_value_a) over (
      partition by ewc.entity_type_b, ewc.identifier_type_b, ewc.identifier_value_b
    ){% endif %} as connections_b_total
  from edges_with_connection_counts ewc
)

select
  edge_id,
  entity_type_a,
  identifier_type_a,
  identifier_value_a,
  entity_type_b,
  identifier_type_b,
  identifier_value_b,
  source,
  _ingested_at,
  edge_uniqueness_hash
from edges_with_total_connection_counts
where
  {% if is_incremental() %}
  -- An edge re-derived from a new event may already exist (same identifier
  -- pair seen before via a different event). Keep the first sighting: its
  -- _ingested_at must stay put so the resolver's watermark treats the edge
  -- as already absorbed. Re-inserting would be harmless (idempotent no-op
  -- downstream) but wasteful.
  not exists (
    select 1
    from {{ this }} existing
    where existing.edge_uniqueness_hash = edges_with_total_connection_counts.edge_uniqueness_hash
  )
  and
  {% endif %}
  -- Filter out identifiers with connections exceeding thresholds (if enabled)
  {% if critical_autofilter or error_autofilter %}
  not (
    {% if critical_autofilter %}
    (connections_a_total > {{ critical_threshold }} or connections_b_total > {{ critical_threshold }})
    {% if error_autofilter %} or {% endif %}
    {% endif %}
    {% if error_autofilter %}
    (connections_a_total > {{ error_threshold }} or connections_b_total > {{ error_threshold }})
    {% endif %}
  )
  {% else %}
  -- Connection filtering disabled
  1=1
  {% endif %}

{% endmacro %}
