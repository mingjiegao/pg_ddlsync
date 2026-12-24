# Operating pg_ddlsync

Run the scripts from the repository root with PostgreSQL 19's `psql`. Use an administrator connection for access to extension metadata and replication origins. Set `PUBLISHER` and `SUBSCRIBER` to the corresponding libpq connection strings, for example `PUBLISHER=service=publisher` if you use connection services.

## Check one node

```sh
psql -X -d "$PUBLISHER" -f tools/status.sql
psql -X -d "$SUBSCRIBER" -f tools/status.sql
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
- **Progress** — An idle worker can show unknown or unequal positions. Run the report again after a published write. Compare the worker's received position with the subscription origin's applied position. Check cumulative apply and table sync errors, and `confl_update_missing` for updates that could not find their target row. Positions cover the whole subscription. They cannot identify the last DDL applied or prove schema parity. A terminal subscriber stores no channel history.
- **Outgoing** — Match slot names to subscribers. Check connectivity and `wal_status` for an inactive slot. The list includes unrelated `pgoutput` streams. Verify coverage at each hop separately. Never compare LSNs from different publishers.

`unknown` means the local catalog or statistics view supplied no value.

## Existing databases

Install the extension on both nodes. Before creating or changing the subscription, check whether the publisher already exports tables in the `ddlsync` schema.

```sql
SELECT pubname, tablename FROM pg_publication_tables
WHERE schemaname = 'ddlsync' ORDER BY 1, 2;
```

Expect only `p_ddl` with `ddl_channel`. A `FOR ALL TABLES` publication created **before** the extension can include both internal tables. Attaching it as-is can cause initial copy errors and prevent registration. For a single plain `FOR ALL TABLES` publication named `p_biz` with no exclusions or sequences, run `ALTER PUBLICATION p_biz SET ALL TABLES;` on the publisher after installing the extension. The hook adds the exclusions. Check the result again. This command replaces the membership list. Preserve existing exclusions and sequence selections if your publication has any. If multiple publications include internal tables, resolve their membership before attaching the channel.

- For an existing subscription, [attach `p_ddl`](../README.md#common-topologies) to the same subscription. Keep the default refresh.
- For a new subscription to a populated table, create the matching table on the subscriber before subscribing and let PostgreSQL copy the data.
- In both cases, [verify readiness](#before-registration) before calling `ddlsync.register_table` on the publisher.

## Before registration

1. On the publisher, wait until all `pgoutput` slots in this database are active and streaming. For the target table, confirm that every subscription carrying its business publication also requests `p_ddl`.
2. On the subscriber, check for a running apply worker and a ready channel. For an [existing subscription](../README.md#common-topologies), attach the channel with the default refresh and wait for the worker to reconnect. Confirm the new publication list.
3. If the publisher table already contains data, create the matching table on the subscriber and let native initial sync finish **before** registering it. The status report lists registered tables. To check a table that is still joining, run this on the subscriber with your subscription name.

```sql
SELECT r.srrelid::regclass AS relation, r.srsubstate AS state
FROM pg_subscription_rel r JOIN pg_subscription s ON s.oid = r.srsubid
WHERE s.subname = 'sub_demo'
ORDER BY 1;
```

Look for `r` on the channel and the existing table. If a published table was added after subscription creation, use `ALTER SUBSCRIPTION sub_demo REFRESH PUBLICATION` to discover it. The default copies rows for newly subscribed tables. Only use `WITH (copy_data = false)` if the existing data already matches. A new empty source table can instead be created by registration.

For A → B → C, run these checks for A → B and again for B → C, using B's business publication on the second link. Confirm both the registration and the resulting schema at C. Run [`ddlsync.check_downstream`](../README.md#checking-a-cascade) on A and B once the table exists there. Each call checks one hop.

## Migration caveats

Check these changes before running a migration. Attaching an existing index can stop replay. Other changes can leave different definitions even when the worker reports zero errors.

| Change | What to do |
| --- | --- |
| Convert a unique index to a constraint | Prefer `ADD CONSTRAINT code_uq UNIQUE (code)` from the start. With an existing index named `code_uq`, `ADD CONSTRAINT code_uq UNIQUE USING INDEX code_uq` can stop replay because the subscriber tries to create a second index with the same name. |
| Drop a column and reuse the name of its dependent constraint | Use two `ALTER TABLE` statements in one transaction. A single statement can leave the replacement constraint missing on the subscriber. |
| Remove a column default | Use `DROP DEFAULT`. On an ordinary column, `SET DEFAULT NULL` can fail with `missing default expression`. |
| Override or remove a `serial` default | Register the empty table first, then change the default. Automatic table creation can otherwise restore `nextval(...)` on the subscriber. |
| Customize an identity sequence | Compare `start_value`, `increment_by` and `cache_size` in `pg_sequences` on both nodes. Bootstrap and incremental changes can leave different sequence options even when row values match. The schema report omits sequence options and current values. |

## Compare definitions

Wait for catch-up and avoid concurrent DDL. Each node supplies an independent, read-only snapshot. Compare only tables that belong on both nodes, especially with selective fan-out.

```sh
psql -X -d "$PUBLISHER"  -f tools/schema.sql > publisher.jsonl &&
psql -X -d "$SUBSCRIBER" -f tools/schema.sql > subscriber.jsonl &&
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

## Recover replication

Pause migrations and coordinate writes across affected tables. Compare the [status reports](#check-one-node) on both ends. Check the subscriber's PostgreSQL log for the subscription name, first error and transaction finish LSN. Compare [schemas and sample rows](#compare-definitions) before choosing a recovery path. If the cause is unclear, keep writes paused.

### Is the transaction still blocked?

A repeated error at the same finish LSN or a subscription disabled on error indicates that replay needs attention. Restore the missing dependency or correct the subscriber to match the schema **before** the failing transaction. The worker retries automatically unless disabled.

For example, if the publisher adds a column of type `app.item_grade` and the subscriber logs `type "app.item_grade" does not exist`, verify the publisher's enum labels and order. For labels A and B in that order, create the type on the subscriber.

```sql
CREATE TYPE app.item_grade AS ENUM ('A', 'B');
```

If disabled, run `ALTER SUBSCRIPTION sub_demo ENABLE`. Let replay add the column and apply queued rows. Creating the column manually could block the retry.

### Did replay already pass the change?

If later rows have arrived but a registration, column or index is missing, inspect the publication list, channel mapping and local history at the sending node. Stop the affected link with `ALTER SUBSCRIPTION sub_demo DISABLE` before repairing it. Turning off `pg_ddlsync.enabled` controls local capture and does not pause incoming replay.

Reconcile the affected schemas and data at a consistent point. If you cannot establish which rows were missed, resynchronize from a verified source snapshot. Keep application writes paused. To restore a missing route, first enable the subscription with `ALTER SUBSCRIPTION sub_demo ENABLE` when safe. PostgreSQL requires an enabled subscription for `REFRESH PUBLICATION`. Refreshing membership cannot rewind acknowledged transactions. Verify all mappings. If the source still has the registration, [refresh it on the original publisher](../README.md#adding-a-subscriber-to-a-registered-table) once the link is streaming.

**Skipping a transaction** with `ALTER SUBSCRIPTION sub_demo SKIP (lsn = '...')` discards the entire remote transaction, including DDL and rows for other tables. Reserve this for a transaction whose effects you have fully reconciled. Use its exact finish LSN from the subscriber log.

### Verify the recovered link

Confirm progress with no increase in error or conflict counts. Check the registration and schema again. Compare historical and queued rows, then verify a fresh write on the affected table and another on an unrelated table in the same subscription. Repeat downstream before reopening migrations.

## Retain channel history

Run cleanup separately on each publisher and transit node. The first command previews the number of eligible events. The second deletes them.

```sh
psql -X -d "$PUBLISHER" -v retention='7 days' -f tools/cleanup.sql
psql -X -d "$PUBLISHER" -v retention='7 days' -v apply=on -f tools/cleanup.sql
```

Retention defaults to seven days. Use a finite positive interval. Each run computes its own cutoff from the database clock. Only rows with `stored_at` **earlier than** the cutoff qualify. Rows exactly at the boundary stay. New rows can age into eligibility between preview and deletion. Autovacuum can reclaim space after deletion.

Choose a window long enough to diagnose outages and export any events you still need to inspect. The remaining rows describe events written locally within the window. Cleanup leaves registrations and business tables intact. It does not send channel deletes downstream.

Subscribers read changes from WAL. A lagging or disconnected subscriber can catch up after cleanup if its slot still retains the necessary WAL. Inspect `confirmed_flush_lsn` and `wal_status` with the status report. Removing history does not advance slots or free WAL pinned by a slot. A missing slot or lost WAL requires resynchronization. Retaining old channel rows cannot recover that stream or initialize a new subscriber.
