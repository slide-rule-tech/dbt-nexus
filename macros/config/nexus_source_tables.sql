{#
  Source-table watermarks for incremental mode.

  One row per source + base table, kept by the package, that is both the
  freshness table and the watermark state for every incremental core model.
  See docs/incremental-identity-resolution.md §2.6.

  Storage is an append-only log (`nexus_source_table_log`) plus a view of the
  latest row per base table (`nexus_source_tables`). Appends never contend,
  so base hooks running on parallel threads cannot conflict.

    latest_ingested_at                newest _ingested_at the base held
    earliest_unprocessed_ingested_at  stamp of the first row above the
                                      processed mark; null = caught up
    processed_through_ingested_at     newest _ingested_at fully processed
                                      through the incremental core
    latest_job_completed_at           wall clock of that run; reference only,
                                      never compared with row stamps

  Three moments:

    1. A base model runs  -> nexus_track_source_table (post-hook) records
       what the base holds and where its unprocessed rows start.
    2. A core model compiles -> nexus_run_cutoff_literal returns the earliest
       unprocessed stamp among the base tables that ran in this invocation.
       Every incremental core model reads `_ingested_at >= cutoff`.
    3. The run ends -> nexus_mark_sources_processed (on-run-end) moves the
       processed mark forward for each base whose whole chain succeeded.

  The clock is always _ingested_at (warehouse landing time). Assumptions: one
  dbt run per project at a time, and no load is writing a base table while
  dbt reads it.
#}

{% macro nexus_source_table_log_relation() %}
  {{ return(api.Relation.create(database=target.database, schema=target.schema, identifier='nexus_source_table_log')) }}
{% endmacro %}

{% macro nexus_source_tables_relation() %}
  {{ return(api.Relation.create(database=target.database, schema=target.schema, identifier='nexus_source_tables')) }}
{% endmacro %}

{% macro nexus_source_tables_far_future() -%}
cast('9999-12-31' as {{ dbt.type_timestamp() }})
{%- endmacro %}

{% macro nexus_source_tables_now() -%}
cast({{ dbt.current_timestamp() }} as {{ dbt.type_timestamp() }})
{%- endmacro %}

{# on-run-start, statement 1 of 2: the append-only log. #}
{% macro nexus_source_table_log_ddl() %}
  {%- if nexus.nexus_incremental_enabled() -%}
create table if not exists {{ nexus.nexus_source_table_log_relation() }} (
  source {{ dbt.type_string() }},
  base_table {{ dbt.type_string() }},
  invocation_id {{ dbt.type_string() }},
  logged_at {{ dbt.type_timestamp() }},
  seq {{ dbt.type_int() }},
  latest_ingested_at {{ dbt.type_timestamp() }},
  earliest_unprocessed_ingested_at {{ dbt.type_timestamp() }},
  processed_through_ingested_at {{ dbt.type_timestamp() }},
  latest_job_completed_at {{ dbt.type_timestamp() }}
)
  {%- else -%}
select 1
  {%- endif -%}
{% endmacro %}

{# on-run-start, statement 2 of 2: the current-state view. Created once. #}
{% macro nexus_source_tables_view_ddl() %}
  {%- if nexus.nexus_incremental_enabled() and execute and load_relation(nexus.nexus_source_tables_relation()) is none -%}
create or replace view {{ nexus.nexus_source_tables_relation() }} as
select
  source,
  base_table,
  latest_ingested_at,
  earliest_unprocessed_ingested_at,
  processed_through_ingested_at,
  latest_job_completed_at,
  invocation_id as last_invocation_id,
  logged_at as updated_at
from (
  select
    l.*,
    row_number() over (
      partition by l.source, l.base_table
      order by l.logged_at desc, l.seq desc
    ) as rn
  from {{ nexus.nexus_source_table_log_relation() }} l
) latest
where rn = 1
  {%- else -%}
select 1
  {%- endif -%}
{% endmacro %}

{# Upgrade seed. The first time a SOURCE is tracked while the incremental
   core already exists, its base tables start their processed mark at that
   source's newest stamp already in the core, so turning tracking on does not
   re-read history. A base table added later to a source that is already
   tracked gets no seed: its whole history is unprocessed, and the first run
   that includes it reaches back and takes it. Returns a scalar SQL
   expression. #}
{% macro nexus_source_table_seed_sql(source) %}
  {%- set null_ts = "cast(null as " ~ dbt.type_timestamp() ~ ")" -%}
  {%- if not execute or flags.FULL_REFRESH -%}
    {{ return(null_ts) }}
  {%- endif -%}
  {%- set parts = [] -%}
  {%- for model_name in ['nexus_events', 'nexus_entity_identifiers'] -%}
    {%- set node = graph.nodes.get('model.nexus.' ~ model_name) -%}
    {%- if node and node.config.materialized == 'incremental' -%}
      {%- set rel = adapter.get_relation(database=node.database, schema=node.schema, identifier=node.alias) -%}
      {%- if rel is not none -%}
        {%- set cols = adapter.get_columns_in_relation(rel) | map(attribute='name') | map('lower') | list -%}
        {%- if '_ingested_at' in cols and 'source' in cols -%}
          {%- do parts.append("(select max(_ingested_at) from " ~ rel ~ " where lower(source) = '" ~ (source | lower) ~ "')") -%}
        {%- endif -%}
      {%- endif -%}
    {%- endif -%}
  {%- endfor -%}
  {%- if parts | length == 0 -%}
    {{ return(null_ts) }}
  {%- endif -%}
  {{ return("coalesce(" ~ (parts | join(", ")) ~ ", " ~ null_ts ~ ")") }}
{% endmacro %}

{# Post-hook for a base model: record what the base holds.

     models:
       my_project:
         sources:
           shopify:
             base:
               +post-hook: "{{ nexus.nexus_track_source_table('shopify') }}"

   `source` must be the source's name in `vars.nexus.sources`. The base must
   expose `_ingested_at` (warehouse landing time). `stats_from` replaces the
   relation the stamps are read from, for a base whose stamps are cheaper to
   read elsewhere (table metadata, for example); it must expose
   `_ingested_at` too. #}
{% macro nexus_track_source_table(source, stats_from=none) %}
  {%- if not nexus.nexus_incremental_enabled() or not execute -%}
select 1
  {%- else -%}
    {%- set log_rel = nexus.nexus_source_table_log_relation() -%}
    {%- set state_rel = nexus.nexus_source_tables_relation() -%}
    {%- set stats_rel = stats_from if stats_from is not none else this -%}
    {%- set key = "source = '" ~ source ~ "' and base_table = '" ~ this.identifier ~ "'" -%}
    {%- set tracked_before = run_query("select count(*) from " ~ log_rel ~ " where source = '" ~ source ~ "' and invocation_id != '" ~ invocation_id ~ "'").columns[0].values()[0] -%}
    {%- set seed = nexus.nexus_source_table_seed_sql(source) if tracked_before == 0 else "cast(null as " ~ dbt.type_timestamp() ~ ")" -%}
    {%- set prev -%}
      select
        coalesce(max(processed_through_ingested_at), {{ seed }}) as mark,
        max(latest_ingested_at) as latest_ingested_at,
        max(latest_job_completed_at) as latest_job_completed_at
      from {{ state_rel }}
      where {{ key }}
    {%- endset %}
insert into {{ log_rel }} (
  source, base_table, invocation_id, logged_at, seq,
  latest_ingested_at, earliest_unprocessed_ingested_at,
  processed_through_ingested_at, latest_job_completed_at
)
select
  '{{ source }}',
  '{{ this.identifier }}',
  '{{ invocation_id }}',
  {{ nexus.nexus_source_tables_now() }},
  1,
  coalesce(s.latest_ingested_at, p.latest_ingested_at),
  s.earliest_unprocessed_ingested_at,
  p.mark,
  p.latest_job_completed_at
from (
  select
    max(b._ingested_at) as latest_ingested_at,
    min(case when m.mark is null or b._ingested_at > m.mark then b._ingested_at end) as earliest_unprocessed_ingested_at
  from {{ stats_rel }} b
  cross join ({{ prev }}) m
) s
cross join ({{ prev }}) p
  {%- endif -%}
{% endmacro %}

{# The run's cutoff, inlined as a timestamp literal: the earliest unprocessed
   stamp among the base tables that ran in this invocation. Incremental core
   models filter `_ingested_at >= cutoff`.

   - A base that did not run in this invocation is ignored: its source
     finals were not rebuilt, and its own next run reaches back to its mark.
   - If no base ran in this invocation (a core-only selection), the earliest
     across all base tables is used.
   - Nothing pending renders a far-future literal: the model reads nothing.
   - An enabled source the model reads, with no tracked base table, fails
     the run.

   Each core model renders its own cutoff when it runs. By then every base
   upstream of it has run its hook, which is all the model needs: the cutoff
   is never later than the first unprocessed row of anything it reads. #}
{% macro nexus_run_cutoff_literal() %}
  {%- if not execute -%}
    {{ return("cast('1970-01-01' as " ~ dbt.type_timestamp() ~ ")") }}
  {%- endif -%}
  {%- set state_rel = nexus.nexus_source_tables_relation() -%}
  {# In run/build the on-run-start hook has created the view; dbt's relation
     cache may not know it yet (it was created by a hook), so it is not
     checked there. Other commands (compile, show) run no hooks. #}
  {%- if flags.WHICH not in ('run', 'build') and load_relation(state_rel) is none -%}
    {{ return("cast('1970-01-01' as " ~ dbt.type_timestamp() ~ ")") }}
  {%- endif -%}

  {%- set rows = run_query("select source, last_invocation_id, earliest_unprocessed_ingested_at from " ~ state_rel).rows -%}

  {# Guard: every enabled source THIS model reads directly (a parent named
     <source>_...) must have a tracked base table. Only those: a base of some
     other source may simply not have run yet in this invocation. #}
  {%- set tracked = [] -%}
  {%- for row in rows -%}{%- do tracked.append(row[0] | lower) -%}{%- endfor -%}
  {%- set parent_names = [] -%}
  {%- for parent_id in model.depends_on.nodes -%}
    {%- if parent_id in graph.nodes -%}{%- do parent_names.append(graph.nodes[parent_id].name | lower) -%}{%- endif -%}
  {%- endfor -%}
  {%- set missing = [] -%}
  {%- for source_name in nexus.nexus_enabled_source_names() -%}
    {%- set reads = namespace(source=false) -%}
    {%- for parent_name in parent_names -%}
      {%- if parent_name.startswith((source_name | lower) ~ '_') -%}{%- set reads.source = true -%}{%- endif -%}
    {%- endfor -%}
    {%- if reads.source and source_name | lower not in tracked -%}{%- do missing.append(source_name) -%}{%- endif -%}
  {%- endfor -%}
  {%- if missing | length > 0 and flags.WHICH in ('run', 'build') -%}
    {{ exceptions.raise_compiler_error(
        "nexus incremental: no tracked base table for source(s) " ~ (missing | join(', '))
        ~ ". Add the post-hook \"{{ nexus.nexus_track_source_table('<source>') }}\" to each "
        ~ "of the source's base models and include them in the run. See "
        ~ "docs/incremental-identity-resolution.md §2.6."
    ) }}
  {%- endif -%}

  {%- set in_run = [] -%}
  {%- set in_run_pending = [] -%}
  {%- set all_pending = [] -%}
  {%- for row in rows -%}
    {%- if row[1] == invocation_id -%}
      {%- do in_run.append(row[0]) -%}
      {%- if row[2] is not none -%}{%- do in_run_pending.append(row[2]) -%}{%- endif -%}
    {%- endif -%}
    {%- if row[2] is not none -%}{%- do all_pending.append(row[2]) -%}{%- endif -%}
  {%- endfor -%}
  {%- set pending = in_run_pending if in_run | length > 0 else all_pending -%}
  {%- if pending | length == 0 -%}
    {{ return(nexus.nexus_source_tables_far_future()) }}
  {%- endif -%}
  {{ return("cast('" ~ (pending | min) ~ "' as " ~ dbt.type_timestamp() ~ ")") }}
{% endmacro %}

{# Names of the enabled sources, from either config pattern. #}
{% macro nexus_enabled_source_names() %}
  {%- set names = [] -%}
  {%- set sources_config = var('nexus', {}).get('sources', {}) -%}
  {%- if sources_config -%}
    {%- for source_name, source_config in sources_config.items() -%}
      {%- if source_config.get('enabled') -%}{%- do names.append(source_name) -%}{%- endif -%}
    {%- endfor -%}
  {%- elif var('sources', none) -%}
    {%- for source in var('sources') -%}{%- do names.append(source.name) -%}{%- endfor -%}
  {%- endif -%}
  {{ return(names) }}
{% endmacro %}

{# For an incremental SOURCE model that reads one base table: that base's
   processed mark as a literal.

     select ... from {{ ref('base_orders') }}
     {% if is_incremental() %}
     where _ingested_at > {{ nexus.nexus_source_table_watermark_literal(ref('base_orders')) }}
     {% endif %}

   Rows above the mark are re-offered until a run carries them all the way
   through the core, so the model must merge on a unique key. #}
{% macro nexus_source_table_watermark_literal(base_relation) %}
  {%- set epoch = "cast('1970-01-01' as " ~ dbt.type_timestamp() ~ ")" -%}
  {%- if not execute -%}
    {{ return(epoch) }}
  {%- endif -%}
  {%- set state_rel = nexus.nexus_source_tables_relation() -%}
  {%- if flags.WHICH not in ('run', 'build') and load_relation(state_rel) is none -%}
    {{ return(epoch) }}
  {%- endif -%}
  {%- set mark = run_query("select max(processed_through_ingested_at) from " ~ state_rel ~ " where base_table = '" ~ base_relation.identifier ~ "'").columns[0].values()[0] -%}
  {%- if mark is none -%}
    {{ return(epoch) }}
  {%- endif -%}
  {{ return("cast('" ~ mark ~ "' as " ~ dbt.type_timestamp() ~ ")") }}
{% endmacro %}

{# on-run-end: move the processed mark forward for every base table that ran
   in this invocation AND whose whole chain succeeded in it: the base, every
   model between it and the incremental core, and every incremental core
   model downstream of it. Anything less (a failure, a skip, a selection
   that stopped short) leaves the row alone, so the next run re-reads from
   the same place. A base that feeds no incremental core model is marked as
   soon as it has run. #}
{% macro nexus_mark_sources_processed(results) %}
  {%- if not execute or not nexus.nexus_incremental_enabled() -%}
    {{ return("select 1") }}
  {%- endif -%}
  {%- set state_rel = nexus.nexus_source_tables_relation() -%}

  {# model results of this invocation #}
  {%- set succeeded = {} -%}
  {%- set id_by_name = {} -%}
  {%- for r in results -%}
    {%- if r.node.resource_type == 'model' -%}
      {%- do succeeded.update({r.node.unique_id: (r.status | string) == 'success'}) -%}
      {%- do id_by_name.update({r.node.name: r.node.unique_id}) -%}
    {%- endif -%}
  {%- endfor -%}
  {%- if succeeded | length == 0 -%}
    {{ return("select 1") }}
  {%- endif -%}

  {# model graph: parents of every model; the incremental core set #}
  {%- set parents = {} -%}
  {%- set ephemeral = {} -%}
  {%- set core = [] -%}
  {%- for node in graph.nodes.values() -%}
    {%- if node.resource_type == 'model' -%}
      {%- do parents.update({node.unique_id: node.depends_on.nodes}) -%}
      {%- if node.config.materialized == 'ephemeral' -%}{%- do ephemeral.update({node.unique_id: true}) -%}{%- endif -%}
      {%- if node.package_name == 'nexus' and node.config.materialized == 'incremental' and 'sources' not in node.fqn -%}
        {%- do core.append(node.unique_id) -%}
      {%- endif -%}
    {%- endif -%}
  {%- endfor -%}

  {# ancestors of the core, the core included #}
  {%- set upstream = {} -%}
  {%- set walk = namespace(frontier=core) -%}
  {%- for i in range(500) -%}
    {%- if walk.frontier | length > 0 -%}
      {%- set next = [] -%}
      {%- for uid in walk.frontier -%}
        {%- if uid not in upstream and uid in parents -%}
          {%- do upstream.update({uid: true}) -%}
          {%- do next.extend(parents[uid]) -%}
        {%- endif -%}
      {%- endfor -%}
      {%- set walk.frontier = next -%}
    {%- endif -%}
  {%- endfor -%}

  {# children, restricted to that set #}
  {%- set children = {} -%}
  {%- for uid in upstream -%}
    {%- for parent in parents[uid] -%}
      {%- if parent in upstream -%}
        {%- if parent not in children -%}{%- do children.update({parent: []}) -%}{%- endif -%}
        {%- do children[parent].append(uid) -%}
      {%- endif -%}
    {%- endfor -%}
  {%- endfor -%}

  {%- set in_run = run_query("select base_table from " ~ state_rel ~ " where last_invocation_id = '" ~ invocation_id ~ "'").columns[0].values() -%}
  {%- set done = [] -%}
  {%- for base_table in in_run -%}
    {%- set base_id = id_by_name.get(base_table) -%}
    {%- if base_id is not none and base_id not in upstream -%}
      {# feeds no incremental core model: nothing to wait for #}
      {%- if succeeded.get(base_id, false) -%}{%- do done.append(base_table) -%}{%- endif -%}
    {%- elif base_id is not none -%}
      {# the chain: everything between this base and the end of the core #}
      {%- set chain = {} -%}
      {%- set walk = namespace(frontier=[base_id]) -%}
      {%- for i in range(500) -%}
        {%- if walk.frontier | length > 0 -%}
          {%- set next = [] -%}
          {%- for uid in walk.frontier -%}
            {%- if uid not in chain -%}
              {%- do chain.update({uid: true}) -%}
              {%- do next.extend(children.get(uid, [])) -%}
            {%- endif -%}
          {%- endfor -%}
          {%- set walk.frontier = next -%}
        {%- endif -%}
      {%- endfor -%}
      {%- set check = namespace(ok=true, reaches_core=false) -%}
      {%- for uid in chain -%}
        {%- if uid in core -%}{%- set check.reaches_core = true -%}{%- endif -%}
        {%- if uid not in ephemeral and not succeeded.get(uid, false) -%}{%- set check.ok = false -%}{%- endif -%}
      {%- endfor -%}
      {%- if check.ok and check.reaches_core -%}{%- do done.append(base_table) -%}{%- endif -%}
    {%- endif -%}
  {%- endfor -%}

  {%- if done | length == 0 -%}
    {{ return("select 1") }}
  {%- endif -%}
  {%- set sql -%}
insert into {{ nexus.nexus_source_table_log_relation() }} (
  source, base_table, invocation_id, logged_at, seq,
  latest_ingested_at, earliest_unprocessed_ingested_at,
  processed_through_ingested_at, latest_job_completed_at
)
select
  source,
  base_table,
  '{{ invocation_id }}',
  {{ nexus.nexus_source_tables_now() }},
  2,
  latest_ingested_at,
  cast(null as {{ dbt.type_timestamp() }}),
  coalesce(latest_ingested_at, processed_through_ingested_at),
  {{ nexus.nexus_source_tables_now() }}
from {{ state_rel }}
where last_invocation_id = '{{ invocation_id }}'
  and base_table in ('{{ done | join("', '") }}')
  {%- endset -%}
  {{ return(sql) }}
{% endmacro %}
