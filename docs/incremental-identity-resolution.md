# Incremental Identity Resolution

**Status:** experimental, flag-gated (`nexus.incremental.enabled`, default
`false`). With the flag off, every model behaves exactly as before.

This document is both the design rationale and the spec. It exists because
incremental entity resolution is not just a materialization change — it
changes what an entity id *is* — and future contributors need the reasoning,
not just the code.

---

## 1. Motivation

Every dbt-nexus run today rebuilds the entire pipeline from scratch: every
event, every identifier, every edge, and a full connected-components traversal
over the whole identity graph. Cost and wall-clock scale with total history,
not with what changed. The blocker to incrementality was identity resolution:
a new event can create a brand-new entity, attach identifiers to an existing
entity, or merge two previously separate entities — and naïve incremental
models can't express "merge."

## 2. Conceptual foundations

### 2.1 Full refresh and incremental are different ontologies

A full-refresh pipeline treats the entity graph as a **pure function of
history**: identity is memoryless, everything can be rederived. An incremental
pipeline treats it as **state that evolves**: entities are born, accrete
identifiers, and merge. Identity acquires a biography.

That difference surfaces as a small impossibility result: an id can be
**content-deterministic** (any two people resolving the same full history get
identical ids — the current hash-of-lexicographically-min-identifier scheme)
or **prefix-stable** (ids never churn as data arrives), but not both. A label
that is stable from birth cannot be a deterministic function of a final set
you haven't seen yet.

Incremental mode picks prefix-stability. Consequences:

- Entity ids become **path-dependent**: they depend on ingestion order.
  Replaying the same data in different batch boundaries yields the same
  *grouping* with possibly different id biographies. Dev and prod can differ.
- A future full refresh reassigns ids (it re-derives content-addressed
  labels). Full refreshes become rare, announced events, not a scheduled
  crutch.

This is acceptable because of the position taken in §2.3.

### 2.2 The partition is monotone; only the labels are hard

If edges only ever *arrive* (never get retracted), connected components are
**monotone**: components merge, never split. Merging is associative,
commutative, idempotent — the partition (which identifiers belong together)
is order-insensitive. All order-sensitivity lives in the *labeling* (which
entity_id names each group).

Monotonicity yields the central computational trick — **prior state is a
graph contraction**:

> The identifier → entity_id mapping from the last run is a *lossless
> summary of all prior connectivity*. Each resolved component enters the next
> run's graph as a single contracted super-node. Connected components then
> run over (touched super-nodes + new identifiers + new edges) only — a graph
> proportional to **batch size**, not history size. Old edges are never
> re-read.

In union-find terms: the persisted mapping is a union-find structure fully
path-compressed after every batch; every identifier points directly at its
root, so "find" is a single join.

An alternative "look-ahead" design (pull the full edge sets of touched
components into a dirty-subgraph and re-run CC over raw edges) is also
correct, but suffers adverse selection: the probability a component is
touched by a batch scales with its activity, which correlates with its size —
so the largest components get fully re-resolved almost every run. Contraction
represents a touched 100k-identifier component as one node. Expansion is kept
conceptually in reserve as the *split surgery* tool (§2.5), not the daily
path.

### 2.3 Entity ids are surrogate keys; identifiers are the API

Every entry point into the system is "look up the entity by an identifier"
(Kevin by his email). So identifiers are the stable external names; entity_id
is internal bookkeeping whose only jobs are (a) consistency at any point in
time, and (b) changing rarely enough that changes are **enumerable**.
Identifier-based lookup is self-healing across merges: the path to the entity
survives even when the id doesn't.

The enumerable-changes property is load-bearing: the incremental algorithm
hands downstream a tight contract — *the set of entity_ids that changed this
run = newly born entities + the merge log*. If ids could churn on pure
accretion (as the content-addressed scheme does when a new identifier sorts
lexicographically first), that contract dissolves and downstream
incrementality is impossible regardless of how clever the resolver is.

Merge survivor selection is inherently arbitrary (CRMs punt it to a human),
so the tie-break serves engineering: **the entity with the most existing
mapping rows survives**, minimizing rewrites; entity_id breaks ties
deterministically.

### 2.4 Downstream tables are caches; the merge log is the invalidation stream

Materialized entity_ids in participants/traits/states are denormalized caches
of "resolve this identifier as of now." A merge is a cache-invalidation event.
The resolution log (§4.5) is the invalidation stream: downstream incremental
models re-emit exactly the rows whose entity_id appears as a
`previous_entity_id` in log entries newer than their watermark. The same
`repointed` rows double as an outbound merge/alias protocol for external
tools (Segment alias, Mixpanel merge, customer.io, …).

### 2.5 Splits are out of the incremental flow, by design

Everything above rests on monotonicity. Three things violate it: retroactive
noise filtering (an identifier's connection count crosses a threshold and its
historical edges get disqualified), data corrections, and deletion requests.
Removing an edge can shatter a component, and no summary kept from the
monotone world can answer "is there another path?" — this is the decremental
connectivity problem, fundamentally harder than incremental (union-find has
no un-union).

Position taken:

- **Merges** are incremental facts, handled every batch.
- **Splits** are rare, local, explicitly-targeted events, handled by
  re-resolving *one component from its raw edges* (the look-ahead/expansion
  algorithm, run on demand) or by full refresh. Never part of the standard
  dbt flow. This is why the raw edge table is retained even though the
  resolver never reads it again.
- **Global full refresh** is reserved for *rule changes* (normalization,
  edge-generation logic), where every component is suspect and nothing can be
  localized.

Consequently, incremental mode is **incompatible with edge autofiltering**
(`edge_quality.critical_autofilter` / `error_autofilter`): admit-then-revoke
filtering is anti-monotone. `create_identifier_edges` raises a compile error
if both are enabled. The monotone replacement — quarantine-on-entry, where an
identifier already known to be promiscuous never bridges anything — is future
work (§7).

### 2.6 Knowledge timeline vs. world timeline

Monotonicity is a claim about the **ingestion** timeline (`_ingested_at`),
not the event timeline (`occurred_at`). The identifier graph is atemporal:
an edge is a set-membership fact, and the partition is order-insensitive, so
out-of-order ingestion is harmless — a 2019 event arriving today produces
exactly the partition it would have produced arriving in 2019. Late data just
means a merge happens later than it could have.

Two consequences with teeth:

1. **Watermarks are always on `_ingested_at`, never `occurred_at`.** Filtering
   the delta by event time silently drops backfills forever.
2. Everything that *interprets* components (traits, states, attribution)
   still orders by `occurred_at`, read off the rows — so those semantics are
   also arrival-order-independent.

#### Where the watermark lives: `nexus_source_tables`

`_ingested_at` is the only watermark clock, and it is tracked **per source
base table**, not per core model. Through v0.15 every incremental core model
asked its own table for `max(_ingested_at)`. That one value was shared by
every source, so a run that rebuilt only some sources moved it forward, and
rows from the other sources that had landed earlier but were modelled later
fell behind it and were dropped.

The package now keeps one row per source + base table
(`macros/config/nexus_source_tables.sql`). It is the freshness table and the
watermark state in one:

| column | meaning | written |
| --- | --- | --- |
| `latest_ingested_at` | newest `_ingested_at` the base held | when the base runs |
| `earliest_unprocessed_ingested_at` | stamp of the first row above the processed mark; null = caught up | when the base runs; cleared when the run succeeds |
| `processed_through_ingested_at` | newest `_ingested_at` fully processed through the incremental core | when the run succeeds |
| `latest_job_completed_at` | wall clock of that run; reference only, never compared with row stamps | when the run succeeds |

Three moments:

1. **A base model runs.** Its post-hook, `nexus_track_source_table('<source>')`,
   records what the base holds and where its unprocessed rows start.
2. **A core model compiles.** `nexus_run_cutoff_literal()` returns the
   earliest `earliest_unprocessed_ingested_at` among the base tables that ran
   in this invocation, and the model reads `_ingested_at >= cutoff`. A base
   that did not run is ignored: its source finals were not rebuilt, and its
   own next run reaches back to its own mark. A daily source therefore never
   holds an hourly run back, and an hourly run never moves a daily source's
   mark. Nothing pending means the model reads nothing.
3. **The run ends.** The package's `on-run-end` hook moves a base table's
   processed mark forward only if its whole chain succeeded in this
   invocation: the base, every model between it and the core, and every
   incremental core model downstream of it. A failure, a skip, or a selection
   that stopped short leaves the row alone, and the next run re-reads from the
   same place. Every merge in the core is idempotent, so re-reading is safe.
   A base that feeds no incremental core model is marked as soon as it runs.

This is the control-table pattern (one cursor per input, advanced only when
the consumer's write commits) combined with the stream-processing low
watermark (a union reads from the minimum of its inputs).

**Setup in a consuming project**: add the hook to each source's base models,
using the source's name from `vars.nexus.sources`:

```yaml
models:
  my_project:
    sources:
      shopify:
        base:
          +post-hook: "{{ nexus.nexus_track_source_table('shopify') }}"
```

The run fails, naming the source, if an enabled source has no tracked base
table. The state lives in the target schema: an append-only
`nexus_source_table_log` and the `nexus_source_tables` view over it, both
created by the package's `on-run-start` hook.

**The rule for source models**: a derived row carries the **greatest**
`_ingested_at` of the base rows it was built from. That is what guarantees
any row affected by new data sits at or above the cutoff. An incremental
source model that reads one base table can filter on that base's mark with
`nexus_source_table_watermark_literal(ref('<base>'))`.

**Turning it on over an existing incremental deployment**: the first time a
source is tracked, its base tables start their processed mark at that
source's newest stamp already in the core, so history is not re-read. A base
table added later to a source that is already tracked starts with no mark:
its whole history is unprocessed, and the first run that includes it reaches
back and takes it.

**Assumptions**: one dbt run per project at a time, and no load is writing a
base table while dbt reads it.

## 3. The algorithm (one incremental run of the resolver)

State carried between runs: the resolved mapping itself (`{{ this }}`).
Nothing else is read from prior runs.

1. **Delta.** Identifier rows and edges with `_ingested_at >=` the run's
   cutoff (§2.6). Both are needed: a single-identifier event produces no edge
   but must still mint or accrete. The delta can include rows an earlier run
   already took (another source in the run reaches further back, or the
   earlier run failed part-way); they are known identifiers and fall out in
   step 2.
2. **Lookup.** Left-join every delta identifier against the prior mapping.
   Each node is *known* (has an entity_id) or *new*.
3. **Contract.** Build the dirty graph: node key = entity_id for known
   identifiers (the super-node), a synthetic `unresolved|type|value` key for
   new ones. Rewrite delta edges in node keys; edges internal to one existing
   entity become self-loops and drop out.
4. **Connected components** over the contracted graph — Jinja-unrolled
   min-label propagation, adapter-generic (plain joins; the graph is tiny).
   Real CC is required, not per-edge classification: within one batch, new
   identifier X can link entity A in one event and new identifier Y in
   another, and Y can link entity B — A∪X∪Y∪B is discoverable only by
   traversal. Iteration count only needs to cover within-batch chain
   diameter (prior components are single nodes), so small constants suffice.
5. **Classify** each resulting component by distinct prior entity_ids:
   - **0** → born: mint an id from the lexicographically-first identifier
     (same format the full path would assign a brand-new component).
   - **1** → accretion: the entity keeps its id.
   - **≥2** → merge: biggest-entity-wins survivor; *every* mapping row of
     every loser is re-pointed to the survivor (the whole component moves,
     including identifiers not in this batch).
6. **Emit the change-set**: new identifier rows (`born` / `accreted`) plus
   re-pointed loser rows (`repointed`, with `previous_entity_id`). Untouched
   entities never appear; dbt's merge never touches their rows.
7. **Stamp** every emitted row with `resolved_at_watermark` = the wall clock
   of the run. This is the decision clock that `nexus_resolution_log` and
   the participants repoint leg read. It is deliberately not derived from
   `_ingested_at`: sources are built in any order, so a later run can
   resolve rows with older stamps than an earlier run did, and the log's
   cursor must still see those decisions as newer. A known identifier seen
   again emits nothing, so re-reading a batch never overwrites a decision
   the log has not consumed yet.

Properties that fall out: empty delta → no-op; duplicate/overlapping batches
→ no-ops (safe under at-least-once delivery and sloppy lookbacks); first run
and `--full-refresh` see empty state and degrade to a full resolution;
multi-batch merge chains (A absorbs B today, C absorbs A tomorrow) compose
because the mapping is always fully compressed.

## 4. dbt implementation

### 4.1 Feature flag

```yaml
vars:
  nexus:
    incremental:
      enabled: true   # default false
```

`nexus_incremental_enabled()` reads the flag;
`nexus_incremental_materialization()` returns `'incremental'` or the previous
default `'table'`, so each model file serves both modes. With the flag off,
compiled SQL is unchanged except for three additive provenance columns on the
resolved tables (§4.4).

### 4.2 No batch coordination

There is no shared batch id and no orchestration requirement. Every
incremental model defines its own delta as "input rows with `_ingested_at`
greater than the max I've already absorbed," checked against its own
`{{ this }}`. Models can run at different cadences, retry, or overlap;
monotonicity + idempotency make the worst case a redundant no-op.

### 4.3 Upstream plumbing

- `process_entity_identifiers` / `nexus_entity_identifiers`: now emits
  `_ingested_at` and appends only rows past the watermark in incremental
  mode. In incremental mode every ER-feeding source MUST expose the column —
  the build fails at compile time naming offenders (§4.7); the legacy
  `occurred_at` fallback survives only in table mode, where no watermark
  exists to corrupt.
- `create_identifier_edges` / `nexus_entity_identifiers_edges`: emits
  `_ingested_at` and `edge_uniqueness_hash`; in incremental mode derives
  edges only from new identifier rows (both endpoints of an edge arrive with
  the same event, so filtering rows filters whole edges) and anti-joins
  against existing hashes so a re-derived edge keeps its first sighting's
  `_ingested_at` (re-inserting would be a harmless but wasteful reprocess).
  Raises a compile error if incremental mode is combined with edge
  autofiltering (§2.5).

### 4.4 The resolver

`nexus_resolved_person_identifiers` / `nexus_resolved_group_identifiers`:

- **Full path** (table mode, first run, `--full-refresh`): the existing
  adapter-dispatched whole-graph traversal, now emitting three additional
  columns: `resolution_reason='full_resolution'`, `previous_entity_id=null`,
  and `resolved_at_watermark=` the wall clock of the run (the same decision
  clock the incremental path stamps, so the log's cursor keeps moving
  forward across full and incremental runs).
- **Incremental path**: `incremental_resolve_identifiers()` implements §3.
  `unique_key=['identifier_type','identifier_value']`; the merge strategy
  overwrites re-pointed rows in place. The macro is adapter-generic — the
  contracted graph is small enough that plain joins work everywhere, so the
  per-warehouse dispatch surface does not grow.

### 4.5 The resolution log

`nexus_resolution_log` (built only when the flag is on): append-only record
of every resolution decision, unioned across ER entity types, cursored on
`resolved_at_watermark`. This is the merge log, the downstream invalidation
stream, and the outbound alias protocol, in one artifact. The cursor is safe
because every decision is stamped with the wall clock of the run that made
it (§3 step 7). (`reobserved` rows, emitted through v0.15 as watermark
bookkeeping, are gone; the log still filters them out of tables built
before.)

It is also the **first table in the package that cannot be rebuilt from
source data**: it records the history of what the pipeline concluded and
when, which is path-dependent on ingestion order. It is protected with
`full_refresh: false`; a full refresh of the resolver appends a new
`full_resolution` epoch rather than erasing history. Treat it as
system-of-record: back it up, never truncate casually.

Caveat: the log captures the mapping's state per run of the log model. If the
resolver runs multiple times before the log runs, intermediate hops for rows
changed twice are collapsed into the latest state. Run the log in the same
DAG invocation as the resolver (the default `dbt run` does).

### 4.6 What is deliberately NOT incremental yet

- **Downstream models** (participants, traits, states, entities): still full
  rebuilds over now-complete mappings — unchanged semantics. Incrementalizing
  them is the natural next phase; each one's delta is (new events) ∪ (rows
  whose entity_id appears in new `repointed` log entries). The wide
  `nexus_entities` pivot may stay a full rebuild indefinitely: its columns are
  discovered at compile time (dynamic schema), and the entity dimension is
  small next to the event-grain tables. Spend the incrementality budget where
  the rows are.
- **Source event-log models**: the *final* source models for gmail and
  google_calendar (`<source>_events`, `_entity_identifiers`,
  `_entity_traits`, `_relationship_declarations`) are now flag-gated
  incrementals — watermark append via `nexus_incremental_source_filter()`
  with a unique-key merge (re-synced upstream records overwrite their prior
  row) and an incremental-only batch dedup (warehouse merges reject
  duplicate keys within one batch). The base/intermediate layers underneath
  stay full rebuilds: that is where the raw-scan cost still lives, and
  incrementalizing them (especially the windowed dedup in `*_base_dedupped`)
  is a separate cost project. Other package sources (segment) and
  consumer-local sources follow the same recipe when wanted.
- **Quarantine / connection-count maintenance** (§7).

### 4.7 Known edge cases and assumptions

- **A load still writing during a run.** The cutoff is taken with `>=` from
  the first unprocessed stamp, so rows sharing a stamp are never split. The
  remaining case is a load that commits rows into a base table, with a stamp
  at or below one dbt has already read, while dbt is reading it: those rows
  land behind the processed mark. Run dbt after loads complete.
- **`_ingested_at` is a hard, all-or-nothing requirement across ER
  sources.** Each base table has its own mark (§2.6), so one source can no
  longer move another's watermark. Within a source the discipline still
  holds: a row emitted *behind* its base table's processed mark is silently
  lost (the backfill case — why an `occurred_at` fallback is forbidden in
  incremental mode), and a derived row must carry the greatest
  `_ingested_at` of the base rows it was built from.
  Enforcement is two-layered: `process_entity_identifiers` fails at compile
  time naming any enabled ER source whose identifiers model lacks the
  column, and the packaged
  `test_incremental_sources_ingested_at_not_null` test catches null values
  at the sources (a null would fail the watermark predicate and vanish
  silently — the core table can never witness its own missing rows).
  Note this is about *timestamp discipline*, not materialization: a source
  model may stay a full-rebuild `table` forever; only its rows' stamps must
  be truthful. For static/seed sources with no loader timestamp, stamp a
  **data-vintage literal** (e.g. the export date, held in a var) and bump it
  when the data changes — every row is re-offered and monotonicity makes
  that an idempotent no-op for already-absorbed rows. The literal belongs in
  the source's base model, so the base table can be tracked like any other. Package sources:
  gmail/google_calendar comply; segment does not yet (`segment_events`
  stamps `current_timestamp()` and the identifiers unpivot drops the column
  entirely) — enabling segment with incremental mode fails loudly until its
  real `loaded_at`/`received_at` is threaded through.
- **`max_recursion` semantics change** in incremental mode: it bounds
  within-batch chain diameter over the contracted graph (small), not
  historical component diameter. The default of 5 is generous; a chain of >5
  distinct entities/identifiers linked in one batch would under-merge (the
  next batch touching them heals it, but don't rely on that — raise the var
  if batches are huge).
- **BigQuery pruning needs literals and a rebuild.** Cutoff predicates
  are inlined as timestamp literals fetched at render time
  (`nexus_run_cutoff_literal`) because BigQuery only reliably
  prunes partitions on constants — a scalar-subquery watermark forces a
  full scan every run. The incremental tables carry
  `partition_by(month(_ingested_at | resolved_at_watermark))` +
  `cluster_by(merge keys)` via the standard `nexus_bq_partition_by` /
  `nexus_cluster_by` toggles (no-ops off BigQuery). Note dbt cannot
  repartition an existing table in place: tables built before these configs
  keep their old layout (and its full-scan merges) until a one-time
  `--full-refresh` rebuilds them — the upgrade guards do NOT catch this
  case since no columns are missing. Measured motivation: a zero-row
  steady-state merge into the unpartitioned SRT identifiers table scanned
  ~280 MiB.
- **Full refresh renumbers.** By design (§2.1). Downstream systems holding
  entity_ids must treat a full refresh as an id-migration event; the log's
  new epoch is the migration record.

## 5. Rollout: no fork

Recommended path for working this into consumer projects over several cycles:

1. The flag defaults **off**; merged to main, the package is inert. No fork
   and no long-lived divergence needed — dbt consumers pin packages by git
   revision, so a consumer opts into a testing cycle with:

   ```yaml
   packages:
     - git: https://github.com/slide-rule-tech/dbt-nexus.git
       revision: <branch-or-tag>
   ```

   and opts into the behavior (independently!) with the var. Two consumers on
   the same revision can run different modes.
2. First enablement in a consumer starts with `dbt run --full-refresh` of the
   resolver subgraph (establishes the epoch), then normal runs.
3. Keep a scheduled partition-equality check (§6.3) during the trust-building
   period.

Forking would only make sense to escape upstream review/permissions — it buys
nothing here and costs continuous rebasing.

## 6. Testing harness (design — not yet implemented)

The core difficulty: incremental correctness is a property of **run
sequences**, not states. dbt's native tests assert post-run state; something
outside dbt must drive the sequence. Three layers:

### 6.1 dbt unit tests (dbt ≥ 1.8) — single-run resolver logic

dbt unit tests can mock `this` as a fixture and force `is_incremental()` via
macro overrides. "Given this prior mapping and these delta rows, the model
emits exactly this change-set" becomes declarative YAML — no warehouse,
milliseconds. One fixture per classification case: born singleton, accretion,
simple merge, within-batch chain (A–X, X–Y, Y–B must unify — exercises the CC
step, not just lookups), survivor selection (bigger entity wins; entity_id
tie-break), loser re-emission includes identifiers absent from the batch.

### 6.2 Multi-run scenario harness on DuckDB — sequence properties

A small script (~50 lines: bash or pytest) plus scenario seeds, against a
throwaway `.duckdb` file. The trick that keeps scenarios declarative is a
**simulated ingestion clock**: the entire scenario lives in one seed with an
`_ingested_at` column; a test-only source shim gates rows with
`where _ingested_at <= var('simulated_now')`; the harness advances the clock:

```
dbt seed
dbt run  --vars 'simulated_now: 2024-01-01'   # batch 1
dbt test                                       # invariants at t1
dbt run  --vars 'simulated_now: 2024-01-02'   # batch 2
dbt test                                       # invariants at t2
```

Scenario list (each is one seed + a clock sequence + expected partitions):

- singleton birth; accretion; simple two-entity merge
- merge chain within a batch; merge chain **across** batches
  (A absorbs B, then C absorbs A — verifies compression composes)
- duplicate batch re-ingestion → byte-identical state (idempotency)
- out-of-order / late arrival → same partition as in-order
- empty batch → no-op
- **property test**: replay the same seed under different batch slicings
  (one big batch, daily, shuffled) and assert identical partitions — this
  tests the order-insensitivity theorem itself, cheaply

Invariants after every step are plain dbt data tests (they ARE state
assertions):

- **partition equality**: a shadow model full-resolves the clock-visible
  slice from scratch; compare **component memberships** (sets of identifiers
  grouped together), ignoring entity_ids — test the theorem, not the
  arbitrary bookkeeping
- every identifier maps to exactly one live entity_id; no mapping row points
  at an entity_id that appears as a `previous_entity_id` loser
- log is append-only and monotone in `resolved_at_watermark`; every
  `repointed` mapping state has a matching log entry
- id format parity: born ids match the full path's format

### 6.3 Production invariant tests (shipped in the package)

The partition-equality and mapping-hygiene checks packaged as generic tests,
run on a schedule against real data. This converts "trust the incremental
logic" into a monitored property and is what makes full refreshes rare rather
than a weekly safety ritual. The classic failure mode it catches: a watermark
bug silently skipping rows, which no single-run test can see.

### 6.4 Where it lives

An `integration_tests/` sub-project inside this repo (the dbt-utils pattern:
its `packages.yml` installs the package via `local: ..`). That is the
"consumer project" — it catches consumed-as-a-package failures (var wiring,
source indirection) without a separate repo. The simulated-clock source shims
belong there, not in package code: a real consumer must never inherit a
`simulated_now` gate. DuckDB is the target for the inner loop (already
supported via `install_duckdb_compat`); a thin nightly cross-adapter smoke
run on BigQuery/Snowflake covers dialect quirks the algorithm's plain joins
mostly avoid.

## 7. v0.13: incremental source layers + core event log

v0.12 made identity resolution incremental; v0.13 extends the same watermark
discipline to everything around it. The package is now **incremental-native**:
converted models are written the clean way (no trailing ORDER BYs, watermark
columns emitted unconditionally); `nexus.incremental.enabled` remains only as
the materialization switch and the ER-mode switch. **Upgrade contract:** a
client bumping to v0.13 runs one `--full-refresh` (the upgrade guards turn any
missed model into a loud error naming the fix).

### 7.1 Append-class conversions

Per-row source models (gmail/gcal normalized + intermediates) follow the
finals recipe verbatim: `nexus_incremental_materialization()` + `unique_key` +
`nexus_incremental_upgrade_guard` + a single `_ingested_at >` watermark filter
in the first CTE that reads the upstream + batch-scoped dedup. One shared
watermark literal must filter EVERY upstream read in the model (see
`gmail_messages_by_account`, which filters both its message scan and its
same-grain participant summary with one literal).

### 7.2 Touched-group rollups

GROUP BY models (`gmail_threads_by_account`, `gmail_messages`,
`gmail_thread_participants`, …) can't append: a new child invalidates its
whole group, and the rollup's own `_ingested_at` is MIN/MAX of the group.
Pattern (macros in `nexus_incremental_touched_groups.sql`;
`gmail_threads_by_account` is the reference conversion):

1. every rollup emits `_watermark_ingested_at = MAX(child _ingested_at)` per
   group — the reliable cursor;
2. incremental runs compute the distinct touched group keys (upstream rows
   past the cursor), widened where group attributes route through other
   rollups (`gmail_messages` unions in ALL messages of touched threads);
3. the unchanged aggregation runs over full upstream inner-joined to the
   touched keys; dbt merges on the OUTPUT-grain unique key. No delete leg:
   children are append-only, so groups only grow. Known caveat: a
   late-arriving thread root re-keys its group — the old-key row lingers
   until the next full refresh.

**Rollup-child clock rule:** any model consuming a rollup must use the
rollup's `_watermark_ingested_at` as its batch clock and re-stamp its own
`_ingested_at` from it (`gmail_thread_events` — this also fixed a live v0.12
bug where thread events froze at first sight).

### 7.3 Core event log

- `nexus_events`, `nexus_event_measurements_unioned`,
  `nexus_event_dimensions_unioned`: the finals recipe over the source unions,
  with `nexus_incremental_require_ingested_at()` enforcing at compile time
  that every unioned client model exposes `_ingested_at` (a union sharing one
  watermark silently drops rows from a source without it). The dimension/
  measurement pivot finals stay full rebuilds (small, and rebuilding avoids
  NULL-backfill divergence when new `is_*` columns appear).
- **Retractions (v0.15.1).** A merge-only log has no delete leg: a source row
  that vanishes stays in `nexus_events` until a full refresh. Sources that
  write *expectations* (an application's "payment expected in November")
  must be able to withdraw them, so a source retracts by stamping
  `_deleted_at` on the row it keeps, and `nexus_events` carries the column
  (NULL for sources without it). The incremental predicate admits a row
  whose `_ingested_at` **or** `_deleted_at` passed the watermark, so a
  tombstone lands even when the source did not bump `_ingested_at`.
  Consumers that mean "what is currently claimed" filter `_deleted_at is
  null`; the package does so for entity interaction timestamps and state
  participants. Identifier, dimension and measurement unions are left as
  they are — they are facts about the event row, and the event row is the
  retraction. Attribution does not yet filter tombstones.
- `nexus_entity_participants`: two legs (macros in
  `incremental_finalize_participants.sql`). The APPEND leg processes batch
  identifier rows against the current resolved mapping;
  `entity_participant_id` is stable at birth. The REPOINT leg consumes
  `nexus_resolution_log` `repointed` rows past the table's own
  `_resolution_log_watermark` cursor and updates `entity_id` in place —
  joining log rows to the CURRENT resolved tables makes it self-healing
  across batches (an unconsumed A→B followed by B→C resolves A directly to
  C). Accepted divergence: post-merge, a (event, entity, role) grain can
  briefly hold two rows under distinct ids; parity checks compare on the
  DISTINCT grain (`it_participants_mapping_parity`).

## 8. Future work

- **Quarantine-on-entry noise filtering**: an incrementally-maintained
  per-identifier connection-count aggregate; identifiers crossing thresholds
  are quarantined *before* their edges enter the graph (monotone-safe:
  admitting late merges; revoking never happens incrementally). Requires the
  resolver's lookup to treat quarantined identifiers as known-but-non-bridging.
- **Downstream incrementalization** off the resolution log (§4.6).
- **Split surgery tooling**: an operator-invoked routine that re-expands one
  component from raw edges, re-resolves it, and emits `split` log entries.
- **Outbox consumers**: per-consumer cursors over the resolution log for
  webhooks / reverse-ETL merge calls (trait-change events belong to the same
  pattern once traits are incremental).
- **Per-source cutoffs inside the core.** The run uses one cutoff, the
  earliest among the base tables in it. The core tables carry `source`, so
  each source could be read from its own cutoff instead, which would shrink
  the re-read when one source in a run reaches much further back than the
  others.
- **Retractions on scoped runs.** The `_deleted_at` leg of `nexus_events`
  still reads from that table's own high-water mark.
- **Segment `_ingested_at` compliance**: thread `loaded_at`/`received_at`
  through `segment_events` and the identifiers unpivot, validated against a
  real segment warehouse.
