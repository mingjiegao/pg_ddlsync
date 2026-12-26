# pg_ddlsync

**Trigger-free DDL replication for PostgreSQL 19.** Add a column on the publisher and write to it in the same transaction. The subscriber applies both changes in order.

After [connecting the two nodes](#1-connect-the-two-nodes), run this on the **publisher**.

```sql
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');

BEGIN;
  ALTER TABLE orders ADD COLUMN qty int;
  INSERT INTO orders VALUES (7, 3);
COMMIT;
```

On the **subscriber**, query the new column after replication catches up.

```sql
SELECT id, qty FROM orders WHERE id = 7;  -- returns (7, 3)
```

## How It Works

![Heap inserts put the DDL event and the order in one WAL stream. On the subscriber, ddlsync_am adds qty before heap inserts order 7 with quantity 3.](./docs/images/pg-ddlsync-flow.svg)

In PostgreSQL, a **table access method (Table AM)** is a table's storage engine. On both nodes, `orders` uses the built-in `heap` AM. The extension builds its custom `ddlsync_am` on top of heap and uses it only for `ddlsync.ddl_channel`.

1. **Heap writes** — A `ProcessUtility` hook captures [supported DDL](#supported-ddl-matrix) on registered tables. The publisher uses the heap insert routine for both the DDL event in `ddl_channel` and the row in `orders`.
2. **One WAL stream** — PostgreSQL decodes both changes from WAL. The `pgoutput` plugin sends them in order through one logical subscription.
3. **Table AM replay** — The apply worker calls `channel_insert()` in `ddlsync_am` to replay the `ALTER TABLE`. It then uses `heap` to insert order 7. Both changes commit together.

**No event triggers or table triggers are required.** Application tables keep their existing storage engines. No PostgreSQL patch or extra worker is needed.

---

## Installation

**This branch uses DDL protocol 2** with a fixed monetary format. Builds using protocol 1, including releases 1.0.0 and 1.1.0, require a [coordinated restart](./docs/validation.md#upgrade-rehearsal). Pause writes and migrations. Drain registration, refresh and DDL events on every hop using the old binaries. Install the same build on all nodes and restart them before resuming replication. Replay stops on a protocol mismatch. The SQL extension version remains `1.0`. No `ALTER EXTENSION UPDATE` is needed.

On each server, install the PostgreSQL 19 development files and put that installation's `pg_config` on your `PATH`. From the extension directory, run the following commands with an account that can write to the PostgreSQL installation.

```sh
pg_config --version  # Expect PostgreSQL 19
make USE_PGXS=1
make USE_PGXS=1 install
```

If you already build PostgreSQL from source, you can also place the extension in `contrib/pg_ddlsync` and run `make -C contrib/pg_ddlsync install` from the built source tree.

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

Start with two fresh PostgreSQL 19 databases on separate servers. Use a database superuser for setup and registration. Table owners can run subsequent migrations. If you already have data or a publication, follow [the existing database steps](./docs/operations.md#existing-databases) first.

The subscriber needs a connection to the publisher. This example assumes a role named `repl` with `LOGIN`, `REPLICATION` and database access. If necessary, create it on the publisher with `CREATE ROLE repl LOGIN REPLICATION;` and configure PostgreSQL authentication. Grant read access to any tables that need an initial copy.

### 1. Connect the two nodes

**On both nodes**, run this once per database. It installs version 1.0 and creates the `p_ddl` publication automatically.

```sql
CREATE EXTENSION pg_ddlsync;
```

**On the publisher**, create the business publication after the extension.

```sql
CREATE PUBLICATION p_biz FOR ALL TABLES;
```

Keep the default text mode when replicating `regclass` references. Binary replication sends local object IDs that can identify a different object on another node. [Check the referenced objects](./docs/operations.md#object-references) before enabling binary mode.

**On the subscriber**, replace the connection details and subscribe to both publications in one command. Run this outside a transaction. The extension sets `streaming = off` automatically.

```sql
CREATE SUBSCRIPTION sub_demo
    CONNECTION 'host=publisher port=5432 dbname=postgres user=repl'
    PUBLICATION p_ddl, p_biz;
```

**On the publisher**, wait for the following query to return `streaming`. If it returns no rows, check the connection in the subscriber log. You can also run [the status report](./docs/operations.md#check-one-node) on the subscriber to verify the worker and channel mapping.

```sql
SELECT state FROM pg_stat_replication WHERE application_name = 'sub_demo';
```

### 2. Create, register and evolve a table on the publisher

Register each published table **while it is empty**, before the first insert. Registration can create the schema, table, indexes, constraints, sequences and comments on the subscriber. For a populated table, [finish native initial sync](./docs/operations.md#before-registration) first. After registration, use ordinary SQL on the publisher.

```sql
CREATE SCHEMA app;
CREATE TABLE app.orders (
    id     serial PRIMARY KEY,
    item   text NOT NULL,
    amount int DEFAULT 0
);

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

Run this on the **subscriber** in a new session. A streaming sender can still be ahead of replay. Wait up to 30 seconds for the final name, registration and both orders, then compare the prices and discounts.

```sql
BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY;
SET LOCAL statement_timeout = '30s';
DO $$
BEGIN
    LOOP
        IF EXISTS (SELECT FROM ddlsync.managed_tables m
                   JOIN pg_class c ON c.oid = m.relid
                   JOIN pg_namespace n ON n.oid = c.relnamespace
                   WHERE n.nspname = 'app' AND c.relname = 'vip_orders') THEN
            EXIT WHEN (SELECT count(*) = 2 FROM app.vip_orders);
        END IF;
        PERFORM pg_sleep(0.2);
    END LOOP;
END $$;
SELECT * FROM app.vip_orders ORDER BY id;
COMMIT;
```

```text
 id |   item   | price | discount
----+----------+-------+----------
  1 | keyboard |   100 |       10
  2 | monitor  |   300 |       50
(2 rows)
```

On timeout, roll back any open transaction. [Check both nodes](./docs/operations.md#check-one-node) and look for the first error for `sub_demo` in the subscriber log before retrying the check.

For day-to-day checks, [inspect replication](./tools/status.sql), [compare schemas](./tools/schema.sql) or [preview channel cleanup](./tools/cleanup.sql). The [operations guide](./docs/operations.md) covers usage and recovery.

---

## SQL API & Configuration

### Extension Objects & Functions

| Object / Function | Description |
| :--- | :--- |
| `ddlsync.register_table(target_table regclass)` | Enroll an already-published table into DDL tracking. Auto-creates missing empty tables on subscribers, or attaches to pre-existing `READY` tables with matching columns. Transactional (`BEGIN...COMMIT` and `DO` loops supported). |
| `ddlsync.refresh_table(target_table regclass)` | Send the current registration to new subscribers. Existing registrations keep their original timestamps. |
| `ddlsync.check_downstream(target_table regclass)` | Check outgoing replication coverage for a table on this node. |
| `ddlsync.unregister_table(target_table regclass)` | Stop DDL tracking for `target_table` across publisher and subscribers without altering publications or interrupting native DML replication. |
| `ddlsync.local_node_id()` | Return the replication origin ID. A database cloned from a template gets its own ID. A physical standby retains the original ID. |
| `ddlsync.managed_tables` | Local metadata registry `(relid regclass PRIMARY KEY, registered_at timestamptz)` of tracked tables. A [full database backup](./docs/operations.md#restore-a-publisher) preserves registrations by name. |
| `ddlsync.ddl_channel` | Channel table (`USING ddlsync_am`) published through the insert-only publication `p_ddl`. Terminal subscribers consume events without storing local channel rows. |

### GUC Parameters (`PGC_SUSET`)

| Parameter | Default | Description |
| :--- | :---: | :--- |
| `pg_ddlsync.enabled` | `on` | Controls local DDL capture and guards. Matching incoming events still replay. To pause both data and DDL, use `ALTER SUBSCRIPTION sub_demo DISABLE` and resume with `ALTER SUBSCRIPTION sub_demo ENABLE`. |
| `pg_ddlsync.require_ready_ddl` | `off` | Check the live routes before managed DDL and again before commit. Guarded migrations must commit directly. See [publisher promotion](./docs/operations.md#publisher-promotion). |
| `pg_ddlsync.required_ddl_slots` | empty | Comma-separated names of expected logical slots. A nonempty list enables migration checks even if `require_ready_ddl` is off. Each named stream must carry the table and `p_ddl`. |
| `pg_ddlsync.require_ready_slot` | `on` | Check slot readiness and publication coverage at registration. Set `off` for single-node offline testing. |
| `pg_ddlsync.allow_subscriber_ddl` | `off` | Emergency override allowing superusers to force local DDL on a subscriber's managed table without emitting downstream events. |

### Publication coverage at registration

With the default settings, at least one active `pgoutput` stream must subscribe to a publication containing the table. Each such stream must include `p_ddl` in the same subscription. A separate subscription to `p_ddl` cannot deliver the table's DDL and data in the same order. Streams for unrelated publications can omit `p_ddl`.

The publisher checks the active senders' `START_REPLICATION` commands before writing the registry or channel. Keep `track_activities` enabled and allow enough space in `track_activity_query_size` for the full command, including long publication lists. If any sender's publication list cannot be verified, registration fails with the slot name and a configuration hint. Recheck coverage when changing subscriptions after registration.

On the publisher, each subscriber must keep at least one of its current publications covering the registered table. Renaming a publication also removes its old name. To replace a route, add the new publication to the affected subscriptions first and wait for streaming. If a slot is offline or its publications cannot be verified, reconnect it before removing the redundant route.

On the subscriber, keep the default refresh when removing publications so PostgreSQL can verify the remaining table mappings. To remove the last route, call `ddlsync.unregister_table('app.orders')` on the publisher and wait for every subscriber to apply it. Before reattaching a populated table, reconcile its data and schema. Use `copy_data = false` only when both already match.

### Adding a subscriber to a registered table

1. Pause DDL for the joining table. Pre-create matching tables on the new subscriber for every table already in the publication. Let PostgreSQL copy existing rows. `copy_data = false` skips the initial row copy for the entire subscription. PostgreSQL still looks up the target tables.
2. Include `p_ddl` and the business publication in one subscription. Wait for streaming and for existing targets to reach `READY`. To let pg_ddlsync create a missing **empty** table, subscribe to `p_ddl` and an empty business publication first. Then add the empty table to that publication on the sender and keep it empty until registration arrives.
3. On the original publisher run `SELECT ddlsync.refresh_table('app.orders');`. Verify the registration in `ddlsync.managed_tables` on the new node before resuming DDL. Repeating the call is safe. It sends metadata only. It cannot restore missing rows or repair earlier schema drift.

### Checking a cascade

For A → B → C, run `SELECT ddlsync.check_downstream('app.orders');` on A and B as a superuser. Each call checks the streams leaving that node. Expect `true` on both. A terminal node or a node with only unrelated streams returns `false`. A matching stream missing `p_ddl` raises an error naming the slot and publication. Wait for inactive or unverifiable slots to be ready before retrying.

The check returns `false` with a warning for either of these filters on a matching stream. Registration still allows intentional filters.

- If C subscribes with `origin = none`, B filters out A's DDL and rows. Use `origin = any` to forward them.
- For each stream, the business publications covering the table must together publish `INSERT`, `UPDATE`, `DELETE` and `TRUNCATE` for full coverage. The warning lists missing operations.

Changing a filter affects future delivery. [Reconcile missed changes](docs/operations.md#did-replay-already-pass-the-change) and verify the registration, schema and rows on C.

### Generated columns

Keep `publish_generated_columns = 'none'` (the default) so each node computes stored generated columns locally. pg_ddlsync rejects incompatible publications during registration, managed table changes and publication changes.

Registration supports different database encodings when PostgreSQL can convert all identifiers, expressions and values between the nodes. Use the [same build of pg_ddlsync](#installation) on every node.

Registration and refresh compare column collation overrides and enum label order. The check follows arrays, domains, composite fields, ranges and multiranges. It includes direct type references and the result types of functions and operators in column and domain defaults, generated expressions, table and domain checks, and indexes. Existing tables need the same column dependencies even when their local defaults differ. Subscriber-only table checks and indexes may use additional enums. An incompatible enum stops the entire registration transaction even if the subscriber creates the table automatically.

When registering a table that already exists on a subscriber, pg_ddlsync compares the SQL expressions for stored and virtual generated columns. If the expressions differ, replay stops before the subscriber registers the table or forwards the event. Correct the column named in the error on the subscriber and retry the original transaction. If the subscription disabled itself on error, enable it again after the correction.

### Shared types, functions and locales

[Compare existing tables](docs/operations.md#compare-definitions) before registration. Registration compares generated expressions, including the names of the functions they call. Use the schema report to compare the function definitions. Check shared types before incremental DDL too. When an ALTER adds a column, changes a column type, sets a default or generation expression, or adds or validates a CHECK, pg_ddlsync checks the final table's enum dependencies once in the same transaction. Creating an expression or partial index performs the same check. These checks include the result types of functions and operators used directly in the expressions. A mismatch rolls back replay of the entire transaction. Ordinary writes do not repeat these checks. Keep locale settings consistent across nodes, especially `lc_monetary` for text replication of `money`.

For an added domain column, replay uses the publisher's default for historical rows and then restores domain inheritance. Keep the domain definitions aligned. During replay, the subscriber rejects domain constraints that order objects by local OID. It checks new column types and follows dependencies of defaults, generated expressions, added or validated checks, index expressions and partial index predicates. If a constraint fails this check, align the domain on the subscriber and retry the whole transaction. An explicit `COLLATE "default"` overrides the domain's own collation. After upgrading an earlier build, check column definitions and existing generated values on both nodes. Installing a new build does not recalculate old rows.

### Local TRUNCATE on a subscriber

The default subscriber guard rejects a local `TRUNCATE` if any named table is registered. The whole statement fails before any table is emptied. Publisher-originated truncation still replicates, and local tables can be truncated independently. The superuser override `pg_ddlsync.allow_subscriber_ddl` also covers local truncation.

After accidental data loss, check `confl_update_missing` in `pg_stat_subscription_stats` even if `apply_error_count` is zero. A later update can skip a missing row. Reconcile the affected rows before resuming writes.

### Common Topologies

[Check existing publications](./docs/operations.md#existing-databases) before attaching the channel.

- **Multi-Hop Cascading (`A -> B -> C`)**: Create a downstream publication on transit node `B` (e.g. `CREATE PUBLICATION p_down FOR ALL TABLES;`) and subscribe `C` to `PUBLICATION p_ddl, p_down`. Node `B` forwards matching DDL events to `C` automatically.
- **Attaching to a Running Native Subscription Online**:
  [Check compatibility first](./docs/operations.md#check-an-existing-subscription). Each database supports one incoming `p_ddl` subscription, including disabled subscriptions. Two-phase replication must be off. For a compatible, enabled subscription, run these statements separately on the subscriber. Skip the first if streaming is already off.

  ```sql
  ALTER SUBSCRIPTION existing_sub SET (streaming = off);
  ALTER SUBSCRIPTION existing_sub ADD PUBLICATION p_ddl;
  ```
  When first attaching `p_ddl` with `ADD PUBLICATION` or `SET PUBLICATION`, keep the default refresh. The extension rejects `refresh = false` because the subscriber needs a local channel mapping to apply DDL. Wait for replication to resume before registering tables. Refreshing an older, incomplete subscription cannot recover events it already skipped.
- [Preview and clean up local channel history](./docs/operations.md#retain-channel-history) on publishers and transit nodes.

---

## Concurrent registration and DDL

Registration and unregistration take an exclusive lock on the target table until commit. DDL waiting on that table checks the latest committed registration after taking its lock, including in a `REPEATABLE READ` or `SERIALIZABLE` transaction. DDL on unrelated tables can proceed independently. The channel takes a `RowExclusiveLock` when an event is written.

On the subscriber, ordinary index builds can proceed alongside readers. Writes to the indexed table can still wait. A table rewrite that needs an exclusive lock can delay later transactions on the same subscription.

## Supported DDL Matrix

You can change or remove a `serial` default before registration and use `SET DEFAULT NULL` on a registered column. When converting an existing column to an identity, clear the old default before ADD IDENTITY. Index attachments run before identity sequences are created, so a rename can release a sequence name. [Identity sequence settings](./docs/operations.md#defaults-and-sequences) replicate with the column definition. Each node keeps its own sequence counter. [Synchronize counters before switching writers](./docs/operations.md#switch-writers-on-postgresql-19).

Register a standalone heap table. A table created with `CREATE TABLE ... OF` has a dependency on a composite type that registration cannot reproduce. Use an ordinary table on both nodes. If the binding is no longer needed, detach it with `ALTER TABLE ... NOT OF` before registration. A composite **column** is supported when its type exists on both nodes. Registered tables cannot become partitions or inheritance parents or children, even inside `CREATE SCHEMA`.

`DROP ... CASCADE` cannot remove a registered column, default, constraint or index indirectly. This also applies to an unregistered table's column or constraint if dropping it would remove a registered default. Drop or replace the dependent objects explicitly on the publisher first. Wait for subscribers to catch up before removing the shared type or function on each node.

Registration and refresh reject invalid publisher indexes. A failed concurrent build can leave one behind. Rebuild it or remove it before retrying. Replaying its definition would create a valid index on the subscriber and could enforce uniqueness there alone.

Object references can have opposite OID order on different nodes. Stored generated columns, backfills on populated tables, enforced table and domain `CHECK` constraints, index expressions and partial index predicates reject ordering by those IDs, including `LEAST`, `GREATEST`, `array_sort` and comparisons such as `ARRAY[a] < ARRAY[b]`. Use stable keys for ordering.

References of the same type support equality, inequality, `IN`, `= ANY` and `NULLIF(a, b) IS NOT NULL`. PostgreSQL may print `::oid` on both references in an equality test. Comparing against numeric IDs or storing the numeric result of `NULLIF(a, b)` is rejected. For a `CHECK` or index that compares against an array literal, the schema report may show `::oid[]` on one node and `::oid` on each element on another. PostgreSQL can print the same reference comparison both ways.

Registration copies logical definitions. Physical placement and tuning, including table and constraint-index fill factors, can differ on each node. Moving a table or an index to another tablespace stays local.

Use `ADD CONSTRAINT ... UNIQUE USING INDEX` or `PRIMARY KEY USING INDEX` to attach an existing unique index on both nodes. A multi-action `ALTER TABLE` can also reuse the name of a constraint removed by `DROP COLUMN`. Related type changes replay together before new generated columns, in either input order.

When a column expression names an index on its own table, create the index before setting the expression. An empty table cannot bootstrap with that reference. Register first and then set the default or add the generated column. When attaching an index under a new name, put dependent new columns and generation expressions in a later statement. This also applies to index references in `regclass[]` literals and defaults inherited from a domain.

Use separate statements in one transaction to drop and recreate the same column name, or to add a column and then alter its default or nullability. Combining these actions on the same column in one `ALTER TABLE` is rejected. For a single backfill, `ADD COLUMN qty integer NOT NULL DEFAULT 4` works directly.

Use one pair of brackets for array columns, such as `integer[]`. PostgreSQL still accepts multidimensional values. Registration and migrations reject declarations like `integer[][]`. Arrays inferred by `LIKE` or `CREATE TABLE AS` can have zero declared dimensions and need an explicit declaration before registration. Check the [schema report](docs/operations.md#compare-definitions) and use the actual element type, for example `ALTER TABLE orders ALTER COLUMN cells TYPE integer[]`.

On a registered table with existing rows, `ADD COLUMN` backfills and implicit `ALTER COLUMN ... TYPE` conversions must be immutable. Both nodes evaluate these expressions independently. For example, `DEFAULT now()` can produce different timestamps, and converting `date` to `timestamptz` depends on the session time zone. The check includes defaults inherited from domains.

Stored generated columns cannot depend on `tableoid`. Logical apply can compute the value before it knows the row's table OID. Stored expressions and backfills on populated tables also reject numeric casts of object references such as `'orders'::regclass::bigint`. Each node resolves the name to its own OID. Use a business key or keep the reference as `regclass` with [compatible text replication](./docs/operations.md). Check existing rows separately after changing a formula.

To use a time-dependent default for future inserts only, add a nullable column first and then use `ALTER COLUMN ... SET DEFAULT now()`. On an empty table you can specify the default directly.

The extension uses ISO dates, full floating-point precision and the C monetary format when it generates and replays DDL. This preserves constant defaults during table creation and backfill even if the migration session uses a different `DateStyle`, `lc_monetary` or a low `extra_float_digits` setting. If an earlier migration used those settings, compare rows that existed before the migration on both nodes. New inserts can match even when older values differ.

| Category | Behavior | Covered Operations |
| :--- | :--- | :--- |
| **Set B: Synchronized** | Deparsed from `pg_catalog` into canonical SQL and replayed on subscribers | `ALTER TABLE` (`ADD/DROP COLUMN`, `ALTER TYPE [COLLATE]`, `SET/DROP DEFAULT`, `SET/DROP NOT NULL`, `SET/DROP EXPRESSION`, `ADD/SET/DROP IDENTITY`, `ADD/VALIDATE/DROP CONSTRAINT` for `PRIMARY KEY` / `UNIQUE` / `CHECK` / named `NOT NULL`, `REPLICA IDENTITY`, multi-subcommand `ALTER TABLE`), `CREATE/ALTER RENAME/DROP INDEX`, `RENAME TABLE/COLUMN/CONSTRAINT`, `COMMENT ON TABLE/COLUMN/INDEX/CONSTRAINT` (user columns only), single-table `DROP TABLE`, `unregister_table()` |
| **Set A: Pass-Through** | Allowed locally on publisher with zero channel overhead | `ALTER TABLE SET/RESET (...)` (`fillfactor`, `autovacuum_*`), `ALTER COLUMN SET STATISTICS/STORAGE/COMPRESSION/OPTIONS`, `OWNER TO`, `GRANT/REVOKE`, publisher triggers/rules/RLS, comments on system columns such as `ctid` and `xmin`, `CLUSTER`, `REINDEX`, `VACUUM` |
| **Set C: Guarded** | Rejected during registration or migration | Unpublished tables, unready slots, typed/partitioned/inherited/unlogged/temp/foreign/zero-column tables, arrays with zero or multiple declared dimensions, foreign keys/exclusion/deferrable constraints (including inline keys), publication row/column filters, `SET SCHEMA`, `SET UNLOGGED`, `ALTER COLUMN TYPE ... USING`, `ADD COLUMN` with `serial`/`IDENTITY`, publisher `CREATE/DROP INDEX CONCURRENTLY`, `DROP ... CASCADE`, `DROP OWNED BY`, and unapproved subscriber local DDL |

---

## Transaction Replay

The same ordering holds for a single subscriber (`A → B`), selective fan-out (`A → B1, B2`) and [multi-hop cascades](#common-topologies) (`A → B → C`).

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

See [migration and upgrade validation](docs/validation.md) for the optional build upgrade, 10,000-table and repeated pause tests. Use the [user test matrix](./TEST_MATRIX.md) to choose scenarios, expected results and stable case IDs when adding tests.

Configure PostgreSQL with `--enable-tap-tests --with-libxml --with-icu` and install the `en_US.UTF-8` and `de_DE.UTF-8` locales for full coverage. These commands run the routine SQL and TAP tests. [CI also runs the short load tests](./TEST_MATRIX.md#checking-routine-coverage).

```sh
make -C contrib/pg_ddlsync check

# Check routine case IDs against the full run before running a subset
(cd contrib/pg_ddlsync && perl tools/check_matrix.pl)

# Run an individual TAP suite:
make -C contrib/pg_ddlsync check PROVE_TESTS=t/001_basic.pl
make -C contrib/pg_ddlsync check PROVE_TESTS=t/002_failures.pl
```

The [SQL suite](./sql/pg_ddlsync.sql) checks registration, DDL generation and rejected commands. The [TAP suites](./t) cover replication, concurrency, schema and data parity, recovery, first-time installation, subscriber onboarding and the operations scripts.
