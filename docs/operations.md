# Operating pg_ddlsync

Run the scripts from the repository root with PostgreSQL 19's `psql`. Use an administrator connection for access to extension metadata and replication origins. Set the usual libpq connection options or replace the sample database names with service names or connection strings.

## Check one node

```sh
psql -X -d publisher -f tools/status.sql
psql -X -d subscriber -f tools/status.sql
```

The report is read-only. It shows the incoming channel subscription, local table mappings and outgoing `pgoutput` slots in that order. For example, a terminal subscriber might show these columns.

```text
 subscription | worker  | requested     | received_lsn | applied_lsn | apply_error_count
 live         | running | {p_ddl,p_biz} | 0/181CB88    | 0/181CB88   | 0

 relation            | registered_at          | mapping | local_publications
 ddlsync.ddl_channel | unknown                | ready   | {p_ddl}
 public.orders       | 2026-01-30 12:00:00+00 | ready   | {}
```

- **Incoming** — `no incoming channel` is normal on a publisher. Unrelated native subscriptions do not count. For `disabled`, check why it was disabled before enabling it. For `stopped`, check worker capacity and PostgreSQL logs. For `waiting for lock`, check the blocking transaction.
- **Mappings** — `local only` means there is no channel subscription. A `ready` mapping can exist even with a stopped worker. Wait for `sync pending` to finish. For `missing mapping`, verify publication membership and reconcile any missed changes before resuming migrations. The channel itself has no registration timestamp. A terminal node usually has no local business publications.
- **Progress** — Run the report again while writes are arriving. Compare the worker's received position with the subscription origin's applied position. Check cumulative apply and table sync errors, and `confl_update_missing` for updates that could not find their target row. Positions cover the whole subscription. They cannot identify the last DDL applied or prove schema parity. A terminal subscriber stores no channel history.
- **Outgoing** — Match slot names to subscribers. Check connectivity and `wal_status` for an inactive slot. The list includes unrelated `pgoutput` streams. Verify coverage at each hop separately. Never compare LSNs from different publishers.

`unknown` means the local catalog or statistics view supplied no value.

## Compare definitions

Wait for catch-up and avoid concurrent DDL. Each node supplies an independent, read-only snapshot. Compare only tables that belong on both nodes, especially with selective fan-out.

```sh
psql -X -d publisher  -f tools/schema.sql > publisher.jsonl &&
psql -X -d subscriber -f tools/schema.sql > subscriber.jsonl &&
diff -u publisher.jsonl subscriber.jsonl
```

The default is all registered tables. To investigate an entry present on only one side, run both commands with `-v table=public.invoice`. Use the schema-qualified name. The report distinguishes `missing table` from `not registered` and includes existing definitions even for an unregistered target.

Each line identifies the table, object, property and value. Matching reports produce no diff. A running worker and ready mappings can still accompany these differences.

```diff
-["public.invoice", "column due", "default", "'2025-01-02'::date"]
+["public.invoice", "column due", "default", "'2025-02-01'::date"]
-["public.invoice", "column total", "generated stored", "(qty * 100)"]
+["public.invoice", "column total", "generated stored", "(qty * 90)"]
```

**Manual review required.** Check differing expressions and index or constraint definitions before changing either node. The report compares catalog SQL, including object names. Matching text cannot prove equivalent function bodies, type definitions, collation implementations or sequence state.

Check data separately on both nodes. Pick the same keys for a row that existed before the migration and one inserted afterwards. For example, with IDs 1 and 2, compare both dates, the exact `float8` bytes and the calculated totals.

```sql
SET DateStyle = 'ISO, YMD';
SELECT id, due, encode(float8send(fee), 'hex') AS fee_bytes, qty, total
FROM public.invoice WHERE id IN (1, 2) ORDER BY id;
```

A corrected default changes future inserts. Check for earlier backfill differences even if the reports now match.

## Retain channel history

Run cleanup separately on each publisher and transit node. The first command previews the number of eligible events. The second deletes them.

```sh
psql -X -d publisher -v retention='7 days' -f tools/cleanup.sql
psql -X -d publisher -v retention='7 days' -v apply=on -f tools/cleanup.sql
```

Retention defaults to seven days. Use a finite positive interval. Each run computes its own cutoff from the database clock. Only rows with `stored_at` **earlier than** the cutoff qualify. Rows exactly at the boundary stay. New rows can age into eligibility between preview and deletion. Autovacuum can reclaim space after deletion.

Choose a window long enough to diagnose outages and export any events you still need to inspect. The remaining rows describe events written locally within the window. Cleanup leaves registrations and business tables intact. It does not send channel deletes downstream.

Subscribers read changes from WAL. A lagging or disconnected subscriber can catch up after cleanup if its slot still retains the necessary WAL. Inspect `confirmed_flush_lsn` and `wal_status` with the status report. Removing history does not advance slots or free WAL pinned by a slot. A missing slot or lost WAL requires resynchronization. Retaining old channel rows cannot recover that stream or initialize a new subscriber.
