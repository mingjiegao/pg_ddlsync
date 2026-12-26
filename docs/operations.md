# Operating pg_ddlsync

Run the scripts from the repository root with PostgreSQL 19's `psql`. Use an administrator connection for access to extension metadata and replication origins. Set `PUBLISHER` and `SUBSCRIBER` to the corresponding libpq connection strings, for example `PUBLISHER=service=publisher` if you use connection services.

## Check one node

```sh
psql -X -d "$PUBLISHER" -f tools/status.sql
psql -X -d "$SUBSCRIBER" -f tools/status.sql
```

The report is read-only. It shows the incoming channel subscription, local table mappings, binary object reference warnings and outgoing `pgoutput` slots. For example, a terminal subscriber might show these columns.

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

### Object references

Before enabling binary replication, review the published column types, including any nested types. On the subscriber, `tools/status.sql` lists non-generated columns declared directly as `regclass` or `regclass[]` on a binary channel subscription, even before registration. Inspect domains and composite fields separately.

PostgreSQL sends the publisher's numeric OID in binary mode. The same number can refer to a different object on the subscriber without an apply error. Prefer stable application keys. For name-based replication, keep `binary = false` and make sure the same qualified names resolve on both nodes.

If binary replication was used, compare the referenced objects by row key on both nodes. For a column expected to reference `public.lookup`, check `ref = 'public.lookup'::regclass` locally. Changing the mode affects future rows only. Reconcile any incorrect references before relying on historical data.

## Publisher promotion

By default a publisher can queue migrations while a subscriber is paused. To require a current route before a migration, run the following as a superuser in the migration session or configure it on every potential publisher.

```sql
SET pg_ddlsync.require_ready_ddl = on;
```

With local capture enabled, the check runs before managed schema changes such as column additions, renames, index creation and table drops. Each matching stream must include `p_ddl`. Without an explicit list, all current `pgoutput` slots in the database must be ready, including unrelated ones. At least one stream must carry a publication for the table. A surviving stream can hide a destination that was already missing at statement start.

For a fan-out migration, give the publisher the expected slot names. Use the slots from the deployment inventory, including any that are currently absent. The names are logical replication slot names on the publisher. Subscription names may differ.

```sql
BEGIN;
SET LOCAL pg_ddlsync.required_ddl_slots = 'shop, archive';
ALTER TABLE public.orders ADD COLUMN qty integer DEFAULT 5;
COMMIT;
```

A nonempty list enables the guard independently. Every listed slot must stream the channel and a business publication covering each changed table. Choose a separate list for a table with different destinations. Unlisted inactive slots may remain offline. Active streams still undergo publication checks. This setting does not change the registration or diagnostic functions.

The publisher rechecks each statement's original scope before commit. Unscoped checks still require all current slots to be ready and every previously matched stream to remain present. A later explicit list or RESET cannot narrow an earlier check. Rolling back to a savepoint removes only the checks for reverted changes. Releasing the savepoint keeps them.

The initial check also runs for IF EXISTS and IF NOT EXISTS. When PostgreSQL skips the change and no event is sent, no commit check is added. Removing publication coverage for a registered table always requires a surviving route. Affected streams must still carry a retained publication at commit, even if the subscriber changed its publication list concurrently.

Use ordinary COMMIT for guarded migrations and publication changes that need a route recheck. PREPARE TRANSACTION fails with SQLSTATE `0A000` while such changes remain, because COMMIT PREPARED may run in a different session. This restriction leaves transactions with only DML, unguarded migrations or rolled-back migration checks unaffected.

A stream can still stop after the final check. These checks do not establish WAL continuity for a recreated slot or guarantee delivery. Ordinary DML, incoming replay and intentional publication filters are unaffected.

### Check a physical standby before promotion

For planned publisher switches, configure native failover slots in advance. Check each subscriber's `pg_subscription.subslotname` and `subfailover` against the deployment inventory. Wait for all table mappings in `pg_subscription_rel` to reach READY (`srsubstate = 'r'`) before using this procedure. Initial copies can require additional table synchronization slots.

Quiesce writes, let pending commits flush and pause the target subscriptions. Wait for the original slots to be inactive. Collect these values on the old publisher for each expected slot. Stop if any expected slot is absent from the result.

```sql
SELECT ddlsync.local_node_id() AS node_id,
       pg_current_wal_flush_lsn() AS target_lsn,
       slot_name, confirmed_flush_lsn AS slot_lsn
FROM pg_replication_slots
WHERE database = current_database() AND plugin = 'pgoutput' AND failover AND NOT active;
```

Check the same database on the physical standby, substituting the recorded values.

```sh
psql -X -d "$STANDBY" -v node_id="$NODE_ID" -v target_lsn="$TARGET_LSN" \
  -v slot="$SLOT" -v slot_lsn="$SLOT_LSN" -f tools/promotion.sql
```

The script is read-only. Inspect the result for **every** expected slot. A successful psql exit only means the query ran. Wait for `positions match` and verify the standby follows the intended timeline. A missing, invalid or unsynchronized slot, a mismatched slot position, or physical replay behind the write cutoff requires investigation. If the original writer failed before a reliable cutoff was recorded, these checks cannot establish zero data loss.

Fence the old writer before promotion. Reconnect existing subscriptions to the promoted server and verify delivery and schema parity at each hop. For a relay, also check its incoming subscription as described below.

If a required slot is missing, pause writes and migrations. A new slot starts at a new position. Channel history cannot recover the intervening data changes. Reconcile schema and rows or provision the subscriber again before resuming.

## Subscriber promotion

A promoted subscriber can receive new rows while missing earlier transactions. The publisher may already have advanced its slot beyond the last change on the standby. A fresh marker and a zero apply error count cannot establish continuity.

For a planned switch, pause local writes and schema changes on both subscriber nodes until resumption. Before disabling the subscription, wait for all its mappings in `pg_subscription_rel` to reach READY (`srsubstate = 'r'`).

Disable the subscription on the old subscriber. Wait for its workers to exit and its slot on the publisher to become inactive. Save the registered table names and subscription mappings. Collect both positions together after this **final disable**, replacing `sales` with the subscription name. If the subscription resumes or reconnects, discard both positions and repeat the procedure. An earlier pair can match a stale standby.

```sql
SELECT ddlsync.local_node_id() AS node_id, s.oid AS subid, s.subslotname AS slot,
       pg_current_wal_insert_lsn() AS target_lsn, o.remote_lsn AS origin_lsn
FROM pg_subscription s
JOIN pg_replication_origin_status o ON o.external_id = 'pg_' || s.oid
WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND s.subname = 'sales' AND NOT s.subenabled
  AND NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subid = s.oid AND pid IS NOT NULL);
```

Stop if the row or a position is missing. Keep the original slot. Verify the physical standby follows the intended timeline, has replayed the disable, and has reached `pg_last_wal_replay_lsn() >= target_lsn`. Fence the old subscriber and promote its standby. Before restarting the server or enabling the subscription, run this read-only check on the promoted node with the recorded values.

```sh
psql -X -d "$PROMOTED" -v node_id="$NODE_ID" -v subid="$SUBID" -v slot="$SLOT" \
  -v target_lsn="$TARGET_LSN" -v origin_lsn="$ORIGIN_LSN" -f tools/subscriber_resume.sql
```

The script requires physical replay through the old subscriber's local WAL cutoff and an exact match with its recorded upstream origin. The publisher's `confirmed_flush_lsn` can advance past the last applied transaction and is unsuitable as a substitute for either value. A nonzero exit means keep the subscription disabled.

The script checks only the current registrations and mappings. Compare both lists with the saved inventory and confirm the original publisher and slot are still in use before enabling the subscription.

This check does not intercept PostgreSQL promotion or automatically pause workers. A standby with an enabled subscription can start applying immediately on promotion. If the old subscriber failed before recording a reliable cutoff, or if the check fails, reconcile the schema and rows against the source or rebuild from a consistent snapshot before resuming.

## Existing databases

Run `CREATE EXTENSION pg_ddlsync;` on both nodes. Installation automatically excludes the channel and registry from existing `FOR ALL TABLES` publications. Existing exclusions, options and sequence membership stay in place. If a publication named `p_ddl` already contains other objects, resolve the naming conflict before installation.

To verify membership on the publisher, expect only `p_ddl` with `ddl_channel`.

```sql
SELECT pubname, tablename FROM pg_publication_tables
WHERE schemaname = 'ddlsync' ORDER BY 1, 2;
```

- For an existing subscription, [check compatibility](#check-an-existing-subscription) before attaching `p_ddl`.
- For a new subscription to a populated table, create the matching table on the subscriber before subscribing and let PostgreSQL copy the data.
- In both cases, [verify readiness](#before-registration) before calling `ddlsync.register_table` on the publisher.

### Check an existing subscription

Run this read-only inventory on the subscriber before changing any settings.

```sql
SELECT subname, subenabled, subslotname, subpublications,
       'p_ddl' = ANY (subpublications) AS has_channel,
       subtwophasestate, substream
FROM pg_subscription
WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY subname;
```

- **Channel** — If the intended subscription has `p_ddl`, [check its mappings](#before-registration). If another subscription has it, stop. Even a disabled subscription occupies the only incoming channel in this database.
- **Two-phase** — Only `subtwophasestate = 'd'` is compatible. For pending (`p`) or enabled (`e`), keep the link unchanged if the workload needs two-phase replication.
- **Streaming** — `substream = 'f'` means off. Switching from on (`t`) or parallel (`p`) changes how large transactions are applied. Schedule the change with the workload owner.

If the workload owner agrees to turn off two-phase replication, pause new prepares. Let the coordinator finish outstanding transactions while replication runs. Check `SELECT gid, prepared FROM pg_prepared_xacts WHERE database = current_database();` on both nodes. Never commit or roll back transactions just to attach the channel.

**Only for this two-phase change**, wait for catch-up, disable the subscription and wait for its workers to exit and its publisher slot to become inactive. Recheck prepared transactions. With none outstanding, run `ALTER SUBSCRIPTION existing_sub SET (two_phase = false);` separately, then `ALTER SUBSCRIPTION existing_sub ENABLE;` and verify replication resumes.

For a compatible running subscription without a channel, [attach `p_ddl`](../README.md#common-topologies) with the default refresh. Wait for the new sender and run [`ddlsync.check_downstream`](../README.md#checking-a-cascade) on a published table.

## Before registration

For a table that already exists on both sides, [compare definitions](#compare-definitions) with `-v table=public.orders` before the first copy or registration. Reconcile differences that affect writes. For example, an extra subscriber CHECK can accept every initial row and stop a later update. Registration and refresh check the column layout and generated formulas, while existing defaults, constraints and indexes stay in place.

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

## Defaults and sequences

When registration creates a table, it preserves owned sequences and the current column defaults. You can rename a `serial` sequence or change or drop the default before registration. After registration, both `DROP DEFAULT` and `SET DEFAULT NULL` follow the resulting PostgreSQL definition.

Owned sequences must be logged before registration. When adding an identity to an existing column, omit `UNLOGGED` or specify `LOGGED`. Once a table is registered, use `ALTER TABLE ... ALTER COLUMN` to change identity settings. Direct renames, drops, definition changes and changes of ownership for its sequences are rejected. This includes attaching a new sequence with `OWNED BY`. A standalone `ALTER SEQUENCE ... RESTART` still changes only the local counter.

A table created with `LIKE ... INCLUDING DEFAULTS` or `INCLUDING ALL` can still reference the template's `serial` sequence. Create that sequence under the same qualified name on every subscriber before registering the copy.

The [schema report](#compare-definitions) compares the identity mode, start, increment, minimum, maximum, cache and cycle settings. These settings replicate when registration creates a table and when you use `ALTER TABLE ... ALTER COLUMN` to add or change an identity. For tables already present on both nodes, compare the definitions before registration. Registration does not repair earlier differences.

Replicated rows carry their assigned IDs. They do not advance the local sequence. The extension leaves `RESTART` and live counters local. If a new identity bound, including one imposed by narrowing the column type, excludes the subscriber's current counter, PostgreSQL needs a valid value to apply the change. In that case the subscriber restarts at the new definition's start value. Check sequence positions before allowing local inserts after a failover.

### Switch writers on PostgreSQL 19

Keep the subscriber free of local writes. PostgreSQL copies sequence counters on request. After **each** copy, use the [subscription query](#before-registration) to confirm every expected sequence appears with state `r`.

1. On the publisher, run `CREATE PUBLICATION p_seq FOR ALL SEQUENCES;` once. This includes **all persistent sequences in the database**, even unrelated ones. Before copying, check `pg_publication_sequences` for `p_seq`. Each sequence must have a matching name and definition on the subscriber and be safe to overwrite.
2. On the subscriber, run `ALTER SUBSCRIPTION sub_demo ADD PUBLICATION p_seq;` for the initial copy. After later registrations replay, run `ALTER SUBSCRIPTION sub_demo REFRESH PUBLICATION;` to discover new sequences. This can also copy new tables. Existing counters stay unchanged.
3. Stop writes, DDL and sequence use on the publisher. Drain sessions holding cached values. Verify the last published transaction arrived, then run `ALTER SUBSCRIPTION sub_demo REFRESH SEQUENCES;` on the subscriber to copy all known counters again.
4. Compare `last_value` and `is_called` on both nodes for each sequence, e.g. `SELECT last_value, is_called FROM public.orders_id_seq;`. Check for conflicts with manually assigned IDs. Run `ALTER SUBSCRIPTION sub_demo DISABLE;` and wait until no worker for it has a non-null `pid` in `pg_stat_subscription`. Fence the old writer before redirecting writes.

If the publisher is unavailable, refresh cannot recover its counters. Keep writes paused until the old writer is isolated, missing rows reconciled and safe next values established from trusted records. Deleted rows and reserved values can make `max(id)` misleading.

#### Run migrations after a permanent handoff

Disabling a subscription pauses apply. As long as the subscription includes `p_ddl`, pg_ddlsync still rejects local DDL on registered tables. Keep the subscription during a temporary pause. Once the new writer has accepted local writes, reconcile both sides before any attempt to resume the old stream.

For a **permanent switch**, complete the checks above and keep the old writer isolated. [Retire the entire incoming subscription](#retire-an-incoming-subscription), including its data stream.

The tables and their registrations remain. Verify the inventory in `ddlsync.managed_tables`, then check the first migration and write. If the new writer has subscribers, verify their [publication coverage](#before-registration) first.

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

The report includes comments on tables, user columns, constraints and indexes. It also lists domain bases, defaults and constraints, enum labels in order, composite fields, collation settings and versions, and definitions of user functions referenced directly by defaults, generated expressions, indexes or constraints. Review function text before sharing a report. It follows column types and types referenced by column or domain defaults, generated expressions, table and domain checks, and indexes. This includes the result types of functions and operators used directly in those expressions. It follows array elements, domain bases, composite fields, ranges and multiranges recursively. It lists directly referenced functions, including those used by nested domain constraints, and the implementations of user-defined operators in these expressions. Compare indirect function calls, external libraries and sequence positions separately.

For XML fragments such as `<a/><b/>`, use `xmloption = content` on both nodes. A subscriber using `document` can reject a native row or an added column's XML default. Align the setting for the apply worker, restart the subscription if needed and let the blocked transaction retry.

For a text range, compare the range collation and its provider, locale and versions, including through multiranges. A range membership test can give different results on the same bounds under different sort rules. If the rules differed, align them and reconcile stored generated values by primary key before resuming writes. Refreshing registration leaves existing rows unchanged.

For example, compare the enum order before relying on a stored column computed from `history[2] > history[1]`. If the enum order previously differed, compare the stored result by primary key on both nodes. Align types and reconcile affected rows before resuming writes. Registration and refresh do not rewrite old rows. Before adding a type dependency, compare enum labels and order on every node, including types used by the proposed expressions. A report of the existing table cannot show a dependency that the migration has yet to introduce.

A table with enum dependencies emits one `check_enums` event after a column addition, type change, SET DEFAULT, SET EXPRESSION, or CHECK addition or validation. The same applies to creating an expression or partial index. The schema report follows these expressions as well. An extra check or index on a subscriber may refer to additional local enums. Each subscriber verifies the final definition before forwarding this event. On a mismatch, correct the definitions and retry the original transaction. Skipping it would also lose any data changes in that transaction.

For `money` defaults, drain pending DDL on all hops before upgrading. Older events can contain locale-specific amounts. Compare historical amounts under the same monetary locale, especially after migrations using decimal commas. Native text replication of rows still requires matching `lc_monetary` settings.

Align types, functions and collations before deploying a migration. When a function changes, check stored results and dependent indexes too. Correcting a function alone leaves old generated values in place. After a failed write, reconcile the target definition and enable the subscription to retry the entire transaction.

Check data separately on both nodes. Pick the same keys for a row that existed before the migration and one inserted afterwards. For example, with IDs 1 and 2, compare both dates, the exact `float8` bytes and the calculated totals.

```sql
SET DateStyle = 'ISO, YMD';
SELECT id, due, encode(float8send(fee), 'hex') AS fee_bytes, qty, total
FROM public.invoice WHERE id IN (1, 2) ORDER BY id;
```

A corrected default changes future inserts. Check for earlier backfill differences even if the reports now match.

## Restore a publisher

A full `pg_dump` includes registered tables by qualified name and preserves registration timestamps. PostgreSQL resolves the names to the new local OIDs. The dump omits historical channel rows. Restoring creates a new origin ID. The extension accepts the two redundant declarations of the insert-only `p_ddl` channel emitted by `pg_dump`.

For a planned cutover, pause DDL and writes on the old publisher and let the subscriber catch up. Keep the old writer fenced. Install the matching build and preload it on the destination server. Restore into an empty database with the required roles in place.

```sh
pg_dump -Fc -d "$PUBLISHER" -f publisher.dump
pg_restore --exit-on-error -d "$RESTORED" publisher.dump
```

Compare the following list on both publishers, then [check publication membership](#existing-databases) and [compare definitions](#compare-definitions) with the subscriber.

```sql
SELECT relid::text, registered_at FROM ddlsync.managed_tables ORDER BY 1;
```

Logical slots do not move with a dump. Keep both sides quiescent. For **every** subscribed business table, compare the restored definition and all rows by key with the subscriber. Counts or samples alone cannot establish equivalence. If writes continued past the backup or the baseline is uncertain, stop and reconcile or rebuild from a consistent snapshot.

Once the snapshots match, [retire the old subscription](#retire-an-incoming-subscription). Disabling it alone still blocks a replacement. Create one subscription to the restored publisher with the recorded business publications and `p_ddl`, a new slot and `WITH (copy_data = false)` to avoid copying the verified rows twice. Check the [new mappings](#before-registration) and [verify delivery](#verify-the-recovered-link) before reopening traffic.

Older dumps that omitted registrations cannot recover them automatically. Compare against an independent inventory and register missing tables after verifying the data and subscription mappings.

### Retire an incoming subscription

Use this only for a permanent switch after verifying the baseline. Keep writes and migrations paused. On the old publisher, save `SELECT ddlsync.local_node_id();` and the [slot status report](#check-one-node). If offline, use the last verified inventory.

On the subscriber, run `ALTER SUBSCRIPTION sub_demo DISABLE;` if needed. Once the workers have exited, expect one row below. Save it alongside the registrations and [mappings](#before-registration) **before** dropping the subscription. Dropping it removes its replication origin. The saved position belongs to the old publisher.

```sql
SELECT s.oid, s.subname, s.subslotname, s.subpublications,
       o.external_id, o.remote_lsn, o.local_lsn
FROM pg_subscription s
JOIN pg_replication_origin_status o ON o.external_id = 'pg_' || s.oid
WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND s.subname = 'sub_demo' AND NOT s.subenabled
  AND NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subid = s.oid AND pid IS NOT NULL);
```

Stop if the subscription, origin or slot is missing or differs from the expected inventory.

- **Old publisher reachable** — Confirm the recorded slot is inactive and ready to retire. Run `DROP SUBSCRIPTION sub_demo;` on the subscriber. PostgreSQL normally removes the remote slot too.
- **Old publisher unavailable** — Keep it isolated. On the subscriber, run `ALTER SUBSCRIPTION sub_demo SET (slot_name = NONE);` then `DROP SUBSCRIPTION sub_demo;` as separate commands. The orphaned slot can retain WAL. When the former publisher is available for maintenance, confirm its identity and that the recorded slot is inactive and permanently retired before removing it with `pg_drop_replication_slot`.

## Recover replication

Pause migrations and coordinate writes across affected tables. Compare the [status reports](#check-one-node) on both ends. Check the subscriber's PostgreSQL log for the subscription name, first error and transaction finish LSN. Compare [schemas and sample rows](#compare-definitions) before choosing a recovery path. If the cause is unclear, keep writes paused.

### Did registration commit on the publisher?

Check both nodes, replacing `public.orders` with the target name. Also check the [subscription mappings](#before-registration) and the first replay error.

```sql
SELECT to_regclass('public.orders') AS target,
       EXISTS (SELECT FROM ddlsync.managed_tables
               WHERE relid = to_regclass('public.orders')) AS registered;
```

- **Fresh table** — If neither side is registered and no earlier registration is pending, finish the [initial checks](#before-registration), then call `ddlsync.register_table('public.orders')` on the publisher.
- **Registered on the publisher only** — The event may still be in flight. If replay is blocked on that registration, fix the target and let the original transaction retry. A second registration fails as a duplicate. If replay already passed the change, follow [gap recovery](#did-replay-already-pass-the-change).
- **Registered on both** — Check for a blocked migration or definition drift. A metadata refresh cannot repair earlier differences.
- **Registered on the subscriber only** — Check for a pending unregister or a missing publisher registration before making changes.

For a populated table blocked on a missing mapping, restore the rows as of the registration point before refreshing membership with `copy_data = false`. This skips copying **all** newly discovered tables. Verify their baselines too. If the original data is uncertain, [reconcile or rebuild](#did-replay-already-pass-the-change).

### Is the transaction still blocked?

A repeated error at the same finish LSN or a subscription disabled on error indicates that replay needs attention. Restore the missing dependency or correct the subscriber to match the schema **before** the failing transaction. The worker retries automatically unless disabled.

For example, if the publisher adds a column of type `app.item_grade` and the subscriber logs `type "app.item_grade" does not exist`, verify the publisher's enum labels and order. For labels A and B in that order, create the type on the subscriber.

```sql
CREATE TYPE app.item_grade AS ENUM ('A', 'B');
```

If disabled, run `ALTER SUBSCRIPTION sub_demo ENABLE`. Let replay add the column and apply queued rows. Creating the column manually could block the retry.

For an **already registered** table, disabling the subscription leaves the local DDL guard active. Suppose the schema comparison and error log confirm an extra subscriber-only `CHECK` named `small` on `public.quotes` blocks a valid update. Disable the subscription, wait for its workers to exit, then as a superuser limit the override to the repair transaction.

```sql
BEGIN;
SET LOCAL pg_ddlsync.allow_subscriber_ddl = on;
ALTER TABLE public.quotes DROP CONSTRAINT small;
COMMIT;
```

Recheck the definition before enabling the subscription. The local correction emits no downstream event. [Verify recovery](#verify-the-recovered-link) at each hop.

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
