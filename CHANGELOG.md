# Changelog

Release notes from 0.16.0 onward. The 2.0 architecture notes are in
[`CHANGELOG-v2.md`](CHANGELOG-v2.md); earlier releases are in the git history
(`chore(release): vX.Y.Z` commits).

## 0.16.0

### Postgres dialect (experimental)

The package now builds on Postgres, next to BigQuery, Snowflake and DuckDB.
"Experimental" means: one real project has been built on it end to end and its
output compared with the same project's BigQuery output, but the dialect has
no release history and several parts of the package are not converted (below).

**Requirements**

- Postgres 16 or later. The safe casts use `pg_input_is_valid()`, which
  arrived in 16.
- Run dbt sessions in UTC (`options: "-c timezone=UTC"` in the profile, or
  `PGOPTIONS`). The package writes `timestamptz` and hashes timestamps as UTC
  text, so ids do not depend on the session time zone, but day boundaries in
  your own models will.
- Add `{{ nexus.install_postgres_compat() }}` to `on-run-start` if you use the
  `nexus.try_to_*` / safe-cast helpers. It creates a small schema,
  `nexus_compat`, holding the `safe_*` functions. Nothing else creates a
  schema.
- Incremental models use `delete+insert` with their `unique_key` on Postgres.

**What was added**

- `macros/cross-adapter/dialect.sql`: `nexus.now()`, `nexus.string_type()`,
  `nexus.type_timestamp()`, `nexus.distinct_on` / `nexus.first_row_order_by`
  and `nexus.qualify_first_row` (Postgres has no `QUALIFY`),
  `nexus.pg_null_order`, `nexus.try_cast`, `nexus.pg_count_distinct_over`.
- `postgres__resolve_identifiers`: identity resolution as a recursive CTE with
  the same traversal and the same choice of surviving entity as the BigQuery
  implementation.
- A `postgres` arm in the cross-adapter JSON, regexp, dedupe, time zone and
  interval helpers, in the event-log, entity, state and relationship macros,
  in the core and metadata models, and in the Gmail source (base,
  normalized-by-account, normalized and intermediate models).
- The integration tests take `--target postgres`.

**Same output as BigQuery**

The Postgres arms are written to return what the BigQuery arms return, not
only to run:

- Ids are the same md5 surrogate keys, provided the key columns are strings
  (a timestamp or float key is hashed from its text form, which each
  warehouse prints differently; the package's own timestamp keys are cast to
  UTC text explicitly).
- BigQuery sorts NULLs first ascending and compares strings by byte; Postgres
  does neither by default. Every ordering that picks a "first" row states its
  NULL placement and uses `COLLATE "C"`, so "first identifier", "latest
  trait" and the surviving entity id do not depend on the database collation.
- Where BigQuery breaks a tie arbitrarily (`ARRAY_AGG(... ORDER BY x LIMIT 1)`
  with equal `x`, `ANY_VALUE`), Postgres breaks it deterministically. Those
  rows can differ from a BigQuery build, and a BigQuery build can differ from
  itself on them.

**Other dialects are unchanged**

Every edit is `{% if target.type == 'postgres' %} … {% else %} <the previous
SQL, untouched> {% endif %}`, or a new `postgres__` dispatch implementation.
See the pull request for how that was checked.

**Not supported on Postgres yet**

These still contain BigQuery / Snowflake SQL only and will fail or are
untested on Postgres:

- sources: `google_calendar`, `segment`, `tracking_plans`
- attribution (touchpoints, attribution models and their results)
- monitoring (anomaly detection)
- semantic layers
- incremental runs of the core models beyond the integration-test scenarios
  (the first build and full refreshes are what has been exercised at size)

**Known differences**

- Type names reported by the metadata models (`nexus_entity_traits_metadata`,
  `nexus_events_metadata`) are Postgres names (`text`, `boolean`, `timestamp
  with time zone`), not BigQuery names.
- Dynamically pivoted column names are truncated by Postgres at 63 bytes;
  keep trait and dimension names shorter than that.
- Regular expressions: `\b` is `\y` on Postgres, and `regexp_replace` needs
  the `'g'` flag to replace every match. The package's own patterns are
  converted; patterns you pass in are yours to convert.
