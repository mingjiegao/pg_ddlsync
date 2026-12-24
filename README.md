# pg_ddlsync

Lightweight, zero-core-patch, trigger-free incremental DDL replication for PostgreSQL 19 logical replication.

`pg_ddlsync` tracks schema changes on explicitly registered tables and replays them in exact WAL LSN order across single-subscriber (`A -> B`), selective fan-out (`A -> B1, B2`), and multi-hop cascading (`A -> B -> C`) topologies.

## Why pg_ddlsync?

- **Zero Core Patch & Trigger-Free**: Pure C extension (`ProcessUtility_hook` + custom `ddlsync_am` Table Access Method) over native `pgoutput` logical replication. No core patches, event triggers, or background daemons.
- **Exact Transactional Ordering**: Interleaved `DML -> DDL -> DML` inside a single `BEGIN ... COMMIT` block is decoded and replayed in strict LSN order. `ROLLBACK` and `SAVEPOINT` aborts discard DDL events automatically with zero subscriber traffic.
- **Zero-Touch Subscribers**: Install the extension and create one subscription once. Calling `ddlsync.register_table()` on an empty published table automatically creates missing schemas, tables, sequences, constraints, indexes, and comments on subscribers and marks `pg_subscription_rel` `READY` without `REFRESH PUBLICATION` (pre-existing synced tables are also supported).
- **Zero-Config Cascading & Fan-Out**: Routes DDL events by publication membership (`FOR ALL TABLES`, `FOR TABLES IN SCHEMA`, `FOR TABLE`) and forwards them hop-by-hop on transit nodes automatically.
- **Selective DDL capture** — The hook can check registration for a DDL command, but unregistered tables emit no DDL events. Routine operations on registered tables (`autovacuum`, `fillfactor`, `SET STATISTICS`, `OWNER TO`, publisher triggers/RLS) stay local.
- **Built-in Guardrails**: Blocks accidental local schema edits on subscribers, detects replication loops, and supports >8 KB DDL payloads via `heap` TOAST.

---

## Installation

Place the extension under `contrib/pg_ddlsync` in a configured and built PostgreSQL 19 source tree. From its root, build and install on every server with an OS account that can write to the PostgreSQL installation.

```sh
make -C contrib/pg_ddlsync
make -C contrib/pg_ddlsync install
```

Set these values in `postgresql.conf` on each node. Append `pg_ddlsync` to any existing preload list. Allow enough replication slots, WAL senders and logical replication workers for your subscriptions and initial table copies.

```ini
wal_level = logical
shared_preload_libraries = 'pg_ddlsync'
track_activities = on
```

**Restart PostgreSQL** on each server. A configuration reload alone cannot load the extension. Check for `logical`, `on` and one row naming the loaded module.

```sql
SHOW wal_level;
SHOW track_activities;
SELECT module_name FROM pg_get_loaded_modules() WHERE module_name = 'pg_ddlsync';
```

## Quick Start

Use two fresh databases on different servers. Run setup, registration and unregistration as a database superuser. Ordinary table migrations can run as the table owner. The subscription connects back to the publisher as a role with `LOGIN`, `REPLICATION`, database access and read access for any initial copies. Configure authentication for that role before creating the subscription.

### 1. Connect the two nodes

On both databases, install the extension before creating the business publication. This creates the `p_ddl` publication automatically.

```sql
CREATE EXTENSION pg_ddlsync;
```

On the publisher, publish the business tables.

```sql
CREATE PUBLICATION p_biz FOR ALL TABLES;
```

On the subscriber, replace the connection details below with the publisher address, database and replication role. Subscribe to both publications in **one subscription**.

```sql
CREATE SUBSCRIPTION sub_demo
    CONNECTION 'host=publisher port=5432 dbname=postgres user=repl'
    PUBLICATION p_ddl, p_biz;
```

From the extension repository root, use administrator connection strings for `PUBLISHER` and `SUBSCRIBER`.

```sh
psql -X -d "$PUBLISHER" -f tools/status.sql
psql -X -d "$SUBSCRIBER" -f tools/status.sql
```

Wait for `sub_demo` to be streaming on the publisher. On the subscriber, check for a running worker, both requested publications and a ready `ddlsync.ddl_channel` mapping. For existing tables or cascades, [check each link before registration](./docs/operations.md#before-registration).

### 2. Create, register and evolve a table on the publisher

```sql
CREATE SCHEMA app;
CREATE TABLE app.orders (
    id     serial PRIMARY KEY,
    item   text NOT NULL,
    amount int DEFAULT 0
);

-- Automatically creates schema + table and marks it READY on Subscriber
SELECT ddlsync.register_table('app.orders');

-- Interleaved DML -> DDL -> DML in a single transaction
BEGIN;
  INSERT INTO app.orders (item, amount) VALUES ('keyboard', 100);
  ALTER TABLE app.orders ADD COLUMN discount int NOT NULL DEFAULT 10;
  INSERT INTO app.orders (item, amount, discount) VALUES ('monitor', 300, 50);
COMMIT;

-- Indexes, column changes, and renames replicate automatically
CREATE INDEX idx_orders_item ON app.orders (item);
ALTER TABLE app.orders RENAME COLUMN amount TO price;
ALTER TABLE app.orders RENAME TO vip_orders;
```

### 3. Verify the subscriber

Wait for replay. On the subscriber, the status report should show `app.vip_orders` as registered and ready. Then query the rows.

```sql
SELECT * FROM app.vip_orders ORDER BY id;
```

```text
 id |   item   | price | discount
----+----------+-------+----------
  1 | keyboard |   100 |       10
  2 | monitor  |   300 |       50
(2 rows)
```

For day-to-day checks, [inspect replication](./tools/status.sql), [compare schemas](./tools/schema.sql) or [preview channel cleanup](./tools/cleanup.sql). The [operations guide](./docs/operations.md) covers usage and recovery.

---

## SQL API & Configuration

### Upgrading from 1.0

Let pending registrations finish and pause schema changes. Install the new files and restart PostgreSQL on each node to reload the preloaded library. Run `ALTER EXTENSION pg_ddlsync UPDATE;` in each participating database before resuming DDL. Existing subscriptions and registrations stay in place.

### Extension Objects & Functions

| Object / Function | Description |
| :--- | :--- |
| `ddlsync.register_table(target_table regclass)` | Enroll an already-published table into DDL tracking. Auto-creates missing empty tables on subscribers, or attaches to pre-existing `READY` tables with matching columns. Transactional (`BEGIN...COMMIT` and `DO` loops supported). |
| `ddlsync.refresh_table(target_table regclass)` | Send the current registration to new subscribers. Existing registrations keep their original timestamps. |
| `ddlsync.check_downstream(target_table regclass)` | Check outgoing replication coverage for a table on this node. |
| `ddlsync.unregister_table(target_table regclass)` | Stop DDL tracking for `target_table` across publisher and subscribers without altering publications or interrupting native DML replication. |
| `ddlsync.managed_tables` | Local metadata registry `(relid oid PRIMARY KEY, registered_at timestamptz)` of tracked tables. |
| `ddlsync.ddl_channel` | Channel table (`USING ddlsync_am`) published through the insert-only publication `p_ddl`. Terminal subscribers consume events without storing local channel rows. |

### GUC Parameters (`PGC_SUSET`)

| Parameter | Default | Description |
| :--- | :---: | :--- |
| `pg_ddlsync.enabled` | `on` | Controls local DDL capture and guards. Matching incoming events still replay. To pause both data and DDL, use `ALTER SUBSCRIPTION sub_demo DISABLE` and resume with `ALTER SUBSCRIPTION sub_demo ENABLE`. |
| `pg_ddlsync.require_ready_slot` | `on` | Check slot readiness and publication coverage at registration. Set `off` for single-node offline testing. |
| `pg_ddlsync.allow_subscriber_ddl` | `off` | Emergency override allowing superusers to force local DDL on a subscriber's managed table without emitting downstream events. |

### Publication coverage at registration

With the default settings, at least one active `pgoutput` stream must subscribe to a publication containing the table. Each such stream must include `p_ddl` in the same subscription. A separate subscription to `p_ddl` cannot deliver the table's DDL and data in the same order. Streams for unrelated publications can omit `p_ddl`.

The publisher checks the active senders' `START_REPLICATION` commands before writing the registry or channel. Keep `track_activities` enabled and allow enough space in `track_activity_query_size` for the full command, including long publication lists. If any sender's publication list cannot be verified, registration fails with the slot name and a configuration hint. Recheck coverage when changing subscriptions after registration.

When removing publications with `DROP PUBLICATION` or `SET PUBLICATION`, keep the default refresh so PostgreSQL can verify the remaining table mappings. You can remove a redundant publication. To remove the last route for a registered table, unregister it on the publisher first and wait for the change to reach every subscriber. Before reattaching a populated table, reconcile its data and schema. Use `copy_data = false` only when both already match.

### Adding a subscriber to a registered table

1. Keep DDL paused for that table while the new node joins. For a populated table, pre-create the matching schema on the new node and let native initial sync copy the rows. If the table is empty, pg_ddlsync can create it on a missing target when you use `copy_data = false`. This option applies to the whole subscription, so first verify that no other table needs an initial copy.
2. Include `p_ddl` and the business publication in one subscription. Wait for streaming and for any existing target tables to reach `READY`.
3. On the original publisher run `SELECT ddlsync.refresh_table('app.orders');`. Verify the registration in `ddlsync.managed_tables` on the new node before resuming DDL. Repeating the call is safe. It sends metadata only. It cannot restore missing rows or repair earlier schema drift.

### Checking a cascade

For A → B → C, run `SELECT ddlsync.check_downstream('app.orders');` on A and B as a superuser. Each call checks only the streams leaving that node. Expect `true` on both. A terminal node or a node with only unrelated streams returns `false`. A matching stream missing `p_ddl` raises an error naming the slot and publication. Wait for inactive or unverifiable slots to be ready before retrying. Verify the table, indexes and rows on C.

### Generated columns

Keep `publish_generated_columns = 'none'` (the default) so each node computes stored generated columns locally. pg_ddlsync rejects incompatible publications during registration, managed table changes and publication changes.

When registering a table that already exists on a subscriber, pg_ddlsync compares the SQL expressions for stored and virtual generated columns. If the expressions differ, replay stops before the subscriber registers the table or forwards the event. Correct the column named in the error on the subscriber and retry the original transaction. If the subscription disabled itself on error, enable it again after the correction.

Keep the definitions of referenced functions consistent across nodes. The check compares the expressions that call those functions and does not inspect their bodies. Before upgrading, let pending registrations finish. Upgrade all nodes before registering more tables with generated columns because older registration events lack the expressions.

### Local TRUNCATE on a subscriber

The default subscriber guard rejects a local `TRUNCATE` if any named table is registered. The whole statement fails before any table is emptied. Publisher-originated truncation still replicates, and local tables can be truncated independently. The superuser override `pg_ddlsync.allow_subscriber_ddl` also covers local truncation.

After accidental data loss, check `confl_update_missing` in `pg_stat_subscription_stats` even if `apply_error_count` is zero. A later update can skip a missing row. Reconcile the affected rows before resuming writes.

### Common Topologies

- **Multi-Hop Cascading (`A -> B -> C`)**: Create a downstream publication on transit node `B` (e.g. `CREATE PUBLICATION p_down FOR ALL TABLES;`) and subscribe `C` to `PUBLICATION p_ddl, p_down`. Node `B` forwards matching DDL events to `C` automatically.
- **Attaching to a Running Native Subscription Online**:
  ```sql
  ALTER SUBSCRIPTION existing_sub SET (streaming = off);
  ALTER SUBSCRIPTION existing_sub ADD PUBLICATION p_ddl;
  ```
  When first attaching `p_ddl` with `ADD PUBLICATION` or `SET PUBLICATION`, keep the default refresh. The extension rejects `refresh = false` because the subscriber needs a local channel mapping to apply DDL. Wait for replication to resume before registering tables. Refreshing an older, incomplete subscription cannot recover events it already skipped.
- **Channel Maintenance** (on publisher and transit nodes):
  ```sql
  DELETE FROM ddlsync.ddl_channel WHERE stored_at < now() - interval '7 days';
  VACUUM ddlsync.ddl_channel;
  ```

---

## Concurrent registration and DDL

Registration and unregistration take an exclusive lock on the target table until commit. DDL waiting on that table checks the latest committed registration after taking its lock, including in a `REPEATABLE READ` or `SERIALIZABLE` transaction. DDL on unrelated tables can proceed independently. The channel takes a `RowExclusiveLock` when an event is written.

## Supported DDL Matrix

On a registered table with existing rows, `ADD COLUMN` backfills and implicit `ALTER COLUMN ... TYPE` conversions must be immutable. Both nodes evaluate these expressions independently. For example, `DEFAULT now()` can produce different timestamps, and converting `date` to `timestamptz` depends on the session time zone. The check includes defaults inherited from domains.

To use a time-dependent default for future inserts only, add a nullable column first and then use `ALTER COLUMN ... SET DEFAULT now()`. On an empty table you can specify the default directly.

The extension uses ISO dates and full floating-point precision when it generates and replays DDL. This preserves constant defaults during table creation and backfill even if the migration session uses a different `DateStyle` or a low `extra_float_digits` setting. If an earlier migration used those settings, compare rows that existed before the migration on both nodes. New inserts can match even when older values differ.

| Category | Behavior | Covered Operations |
| :--- | :--- | :--- |
| **Set B: Synchronized** | Deparsed from `pg_catalog` into canonical SQL and replayed on subscribers | `ALTER TABLE` (`ADD/DROP COLUMN`, `ALTER TYPE [COLLATE]`, `SET/DROP DEFAULT`, `SET/DROP NOT NULL`, `SET/DROP EXPRESSION`, `ADD/SET/DROP IDENTITY`, `ADD/VALIDATE/DROP CONSTRAINT` for `PRIMARY KEY` / `UNIQUE` / `CHECK` / named `NOT NULL`, `REPLICA IDENTITY`, multi-subcommand `ALTER TABLE`), `CREATE/ALTER RENAME/DROP INDEX`, `RENAME TABLE/COLUMN/CONSTRAINT`, `COMMENT ON TABLE/COLUMN/INDEX/CONSTRAINT`, single-table `DROP TABLE`, `unregister_table()` |
| **Set A: Pass-Through** | Allowed locally on publisher with zero channel overhead | `ALTER TABLE SET/RESET (...)` (`fillfactor`, `autovacuum_*`), `ALTER COLUMN SET STATISTICS/STORAGE/COMPRESSION/OPTIONS`, `OWNER TO`, `GRANT/REVOKE`, publisher triggers/rules/RLS, `CLUSTER`, `REINDEX`, `VACUUM` |
| **Set C: Guarded** | Rejected pre-execution to preserve replication invariants | Unpublished tables, unready slots, partitioned/inherited/unlogged/temp/foreign/zero-column tables, foreign keys/exclusion/deferrable constraints, publication row/column filters, `SET SCHEMA`, `SET UNLOGGED`, `ALTER COLUMN TYPE ... USING`, `ADD COLUMN` with `serial`/`IDENTITY`, publisher `CREATE/DROP INDEX CONCURRENTLY`, `DROP ... CASCADE`, `DROP OWNED BY`, and unapproved subscriber local DDL |

---

## How It Works

A transaction adds `qty` to the registered table `orders(id)` and inserts an order using the new column. The publisher records the DDL as a row in `ddlsync.ddl_channel`. That row and the order enter the same WAL stream.

![The publisher writes a DDL event and an order to WAL. One logical subscription delivers both changes. The subscriber adds qty before inserting order 7 with quantity 3.](./docs/images/pg-ddlsync-flow.svg)

Only the channel uses `ddlsync_am`, a custom table access method based on PostgreSQL's heap AM. Business tables keep their existing access methods. The publisher writes channel rows through the native heap insert routine. On the subscriber, the apply worker calls `channel_insert()` to replay the DDL before inserting the order. Both changes commit together.

If the affected table belongs to a local business publication, the subscriber writes a channel row with the local publication names for the next hop. A terminal subscriber consumes the event without storing a channel row.

<details>
<summary>How PostgreSQL replays inserts on both sides of an ALTER TABLE</summary>

In this example, the first insert uses the old schema and the second uses the new one. The LSNs are illustrative. The stream shows relation messages for tables whose definitions have not yet been sent or have changed.

```text
========================================================================================
1. PUBLISHER BACKEND: Transactional Execution & WAL Generation (XID 500)
========================================================================================

  SQL Statement in Transaction               WAL Record Appended (Strictly Ordered LSN)
  ----------------------------------------   ------------------------------------------
  INSERT (1, 'old')                     ---> LSN 100: XLOG_HEAP_INSERT on app.customers
                                                      (2-col tuple, cmin=0)
  ALTER TABLE ... ADD COLUMN score ...  ---> LSN 200: Catalog updates (pg_attribute)
    |                                                 + XLOG_HEAP_NEW_CID
    | (standard_ProcessUtility returns)               + SharedInvalidation (customers)
    v
  ddlsync_ProcessUtility -> write_event ---> LSN 210: XLOG_HEAP_INSERT on ddl_channel
    (delegates to heapam->tuple_insert)               (op='ddl', sql='ALTER...')
  INSERT (2, 'new', 7)                  ---> LSN 300: XLOG_HEAP_INSERT on app.customers
                                                      (3-col tuple, cmin=2)
  COMMIT (or ROLLBACK)                  ---> LSN 400: XLOG_XACT_COMMIT (or ABORT)


========================================================================================
2. PUBLISHER WALSENDER: ReorderBuffer + pgoutput Decoding (After LSN 400 Commit)
========================================================================================

  [LSN 100] Historic snapshot @ cmin=0 (sees 2 cols):
            Emits 'R' (customers: id, note) + 'I' (1, 'old')
                 |
                 v
  [LSN 200] Catalog change + REORDER_BUFFER_CHANGE_INVALIDATION:
            Advances historic snapshot to cmin=1 (sees 3 cols)
            rel_sync_cache_relation_cb() resets customers schema_sent = false
                 |
                 v
  [LSN 210] Change on ddlsync.ddl_channel (published via p_ddl):
            Emits 'R' (ddl_channel) + 'I' (canonical 'ALTER TABLE ...' event)
                 |
                 v
  [LSN 300] Historic snapshot @ cmin=2 (sees 3 cols, schema_sent == false):
            Re-emits updated 'R' (customers: id, note, score) + 'I' (2, 'new', 7)
                 |
                 v
  [LSN 400] Emits 'C' (COMMIT)


========================================================================================
3. SINGLE LOGICAL REPLICATION STREAM (PUBLICATION p_ddl, p_biz; streaming = off)
========================================================================================

  'B'  BEGIN
  'R'  customers (2 columns)  -> 'I' (1, 'old')
  'R'  ddl_channel            -> 'I' (ALTER TABLE event)
  'R'  customers (3 columns)  -> 'I' (2, 'new', 7)
  'C'  COMMIT


========================================================================================
4. SUBSCRIBER APPLY WORKER: Synchronous DDL Replay & Relcache Remapping
========================================================================================

  (a) 'I'(1,'old')     -> Inserts 2-col tuple into local app.customers.
  (b) 'I'(ddl_channel) -> TableAM channel_insert() -> apply_event():
                          1) Executes canonical ALTER TABLE ... ADD COLUMN score ...
                          2) CommandCounterIncrement() invalidates LogicalRepRelMap
                             (customers->localrelvalid = false).
                          3) A terminal subscriber stores no channel row.
                             A transit node writes the event for the next hop.
  (c) 'R'(3c) + 'I'    -> Rebuilds 3-column attrmap and inserts (2, 'new', 7).
  (d) 'C' (COMMIT)     -> Commits row 1, the ALTER TABLE, and row 2 atomically.
```

</details>

---

## Testing

Run both the single-node `pg_regress` suite and the multi-node `PostgreSQL::Test::Cluster` Perl TAP suites (configure PostgreSQL with `--enable-tap-tests`):

```sh
make -C contrib/pg_ddlsync check

# Run an individual TAP suite:
make -C contrib/pg_ddlsync check PROVE_TESTS=t/001_basic.pl
make -C contrib/pg_ddlsync check PROVE_TESTS=t/002_failures.pl
```

- [sql/pg_ddlsync.sql](./sql/pg_ddlsync.sql): Single-node metadata, registration, DDL synthesis, and guardrail regression tests.
- [t/001_basic.pl](./t/001_basic.pl): End-to-end functional, full DDL syntax, 3-node cascading (`A -> B -> C`), and selective fan-out routing tests.
- [t/002_failures.pl](./t/002_failures.pl): Guardrail rejections, `ROLLBACK` / `SAVEPOINT` aborts, subscriber conflict auto-recovery, and `SKIP (lsn = ...)` tests.
- [t/003_historical_rows.pl](./t/003_historical_rows.pl) checks historical row values, schema parity, and rejection of unsafe rewrites across time zones.
- [t/004_concurrency.pl](./t/004_concurrency.pl) checks concurrent registration, unregistration, index builds, and DDL on unrelated tables.
- [t/005_subscription_coverage.pl](./t/005_subscription_coverage.pl) checks publication coverage, quoted identifiers, unavailable sender activity, and DDL and DML replay.
- [t/006_ddl_constants.pl](./t/006_ddl_constants.pl) checks date and floating-point defaults, backfilled rows, and restoration of session settings.
- [t/007_generated_expressions.pl](./t/007_generated_expressions.pl) checks generated expressions across databases, rejection before forwarding, and replay after correction.
