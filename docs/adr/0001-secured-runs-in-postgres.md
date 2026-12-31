---
status: accepted
---

# Secured runs live in Postgres with row-level security; unsecured runs stay in DuckDB

When the security extension is loaded, ExperimentTracking records runs in a `tracking` schema in the platform's PostgreSQL. There, forced row-level security limits every query to the caller's organization, which the platform binds with `app.begin_request`. Without the security extension, runs stay in the deployment's `registry.duckdb`, as today. One registry thus has two storage engines. We accept that because isolation between organizations has to be enforced by the database, and the platform's guarantees (forced row-level security, `SECURITY DEFINER` functions, the audit chain) exist only in Postgres. A deployment without organizations should not have to run Postgres.

## Considered options

- **One `registry.duckdb` per organization** (rejected). It would keep the current code, but isolation would rest on folder layout and on every code path picking the right file. A wrong path silently mixes tenants, and the platform's audit and permission functions could not be used inside the same transaction as the run rows.
- **Postgres for every deployment** (rejected). It would leave one engine, but local development, the open demos and the open-source core would all need a Postgres they get nothing from.

## Consequences

- ExperimentTracking keeps **one** registry implementation. Its table is in `registry.duckdb`, or in the platform's Postgres attached to DuckDB (`ATTACH … (TYPE postgres)`) with the application login. Measured on 2026-12-13 with DuckDB 1.5.5 against the platform's schema:
  - reads through the attach see only the bound organization's rows when the DuckDB transaction starts with `CALL postgres_execute(…, 'SELECT app.begin_request(…)')`;
  - DuckDB's own `INSERT` is refused, because it writes with `COPY`, which Postgres forbids on tables with row-level security.

  So when secured, the write statements go to Postgres as raw SQL in the bound transaction: `insert_entry` through `postgres_execute`, and run IDs from `tracking.start_run(config) RETURNS bigint` called through `postgres_query`, in place of a DuckDB sequence.
- The secured registry's schema (table, policies, `tracking.start_run`) comes from a migration, not from `initialize_registry` at startup: the application role may not create objects.
- A training run spans two transactions (check, then record the start; train with no transaction open; record the end as the same caller), because a bound transaction may not stay idle longer than 60 s.
- Moving an unsecured deployment's runs into a secured one is a migration, not a configuration change.
