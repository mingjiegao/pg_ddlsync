# Migration and upgrade validation

Run the following commands from a PostgreSQL 19 source tree built with TAP support, with the extension in `contrib/pg_ddlsync`. Each test builds its own local databases. Keep the standard [test matrix](../TEST_MATRIX.md) run separate, because a focused `make check` replaces the TAP logs.

## Reproducible migration sequences

`t/078_migration_sequences.pl` runs 16 steps each for seeds 19 and 97. Each step uses the columns of a native PostgreSQL temporary table to choose legal DDL, including reuse of dropped column names. The test runs the same transaction on the publisher. After a marker reaches the subscriber it compares both schemas and all rows with the temporary table, including after rollback and rollback to a savepoint.

The TAP log records the seed, step and SQL in execution order. Append a failing seed or try additional sequences with the following command.

```sh
PG_DDLSYNC_SEEDS=1,7,42 make -C contrib/pg_ddlsync check PROVE_TESTS=t/078_migration_sequences.pl
```

## Cross-table retry and concurrent cleanup

```sh
make -C contrib/pg_ddlsync check PROVE_TESTS=t/063_operations.pl
```

Two sessions migrate orders and payments in opposite order. The test forces a lock timeout, checks that the failed session left no changes, and retries while the subscriber is paused. Cleanup and vacuum overlap a later uncommitted migration. After resuming, the subscriber must apply the queued changes in order, increment the payment once and accept a fresh default and insert.

## Wide tables

```sh
PG_DDLSYNC_SCALE=smoke make -C contrib/pg_ddlsync check PROVE_TESTS=t/092_scale.pl
PG_DDLSYNC_SCALE=full PG_TEST_TIMEOUT_DEFAULT=1800 \
  make -C contrib/pg_ddlsync check PROVE_TESTS=t/092_scale.pl
```

The smoke run uses 20 tables and runs by default with `PG_DDLSYNC_LOAD=1`. The full run creates 10,000 tables on each node, each with a primary key, two secondary indexes and 64 integer data columns. Every table receives one historical row, a new column with its own constant default, and a second row with an explicit override. Check all fields, registrations, valid index counts, defaults and apply errors. The test reports writer time, additional catch-up time and database sizes. Record the PostgreSQL build, hardware and available disk space when comparing runs. Allow room for WAL, logs and temporary files beyond the database sizes.

Both modes require an explicit `PG_DDLSYNC_SCALE` setting. Routine CI and `PG_DDLSYNC_LOAD=1` alone skip this workload.

## 24-hour soak

```sh
PG_DDLSYNC_LOAD=1 PG_DDLSYNC_SOAK_SECONDS=86400 \
  PG_DDLSYNC_PAUSE_INTERVAL=1800 PG_DDLSYNC_SUBSCRIBERS=2 PG_DDLSYNC_SOAK_TPS=200 \
  make -C contrib/pg_ddlsync check PROVE_TESTS=t/091_soak.pl
```

Use a dedicated host with enough headroom for a slow subscriber's retained WAL. Four clients update 1,024 keys during repeated migrations. The final subscriber pauses about once every 30 minutes for approximately 60 seconds. A new payment marker measures catch-up after each pause. Omit `PG_DDLSYNC_PAUSE_INTERVAL` for a single initial pause. To exercise repeated pauses quickly, use a 12-second run with a 4-second interval. Compare latency percentiles, backlog, retained WAL, database size and final catch-up time across equivalent runs. Verify both destinations match the publisher and each other after the last migration. A short run validates the workload setup only.

## Upgrade rehearsal

CI installs pg_ddlsync 1.1.0 on the same PostgreSQL build in a separate prefix. To run the same-major binary replacement test locally, set `PG_DDLSYNC_PREVIOUS_INSTALL` to an absolute installation prefix containing a compatible previous PostgreSQL 19 build, its pg_ddlsync binary and the same 1.0 SQL catalog layout. Use matching build options and block sizes.

```sh
PG_DDLSYNC_PREVIOUS_INSTALL=/path/to/previous/install \
  make -C contrib/pg_ddlsync check PROVE_TESTS=t/062_build_upgrade.pl
```

The test stops both temporary servers with the original binary, starts the same data directories with the current build and checks registration refresh, schema, generated values and a fresh migration. With a protocol 1 build, it queues a monetary backfill, confirms that protocol 2 refuses the old event, then restarts the old binaries to drain it. It compares the original amount with a new write after the upgrade. Install es_AR.UTF-8 or de_DE.UTF-8 to exercise decimal commas. It leaves both installations untouched.

Protocol 1 events carry locale-specific monetary literals. Protocol 2 always uses the C locale for DDL. Protocol 2 also counts characters in registration signatures across server encodings. The worker checks the protocol before filtering publications. A version mismatch stops replay even on a branch that would have skipped that event. Keep writes paused and drain pending events with the original matching binaries and locale settings. Do not skip the transaction. Previously applied rows in the channel history do not need to be removed.

Rehearse on copies of the deployment with representative tables and data. A dump and restore validates logical reconstruction. A binary replacement or PostgreSQL major upgrade needs its own rehearsal.

1. Record the source and destination PostgreSQL versions, extension build identifiers, SQL extension versions and configuration on each node. Inventory the registered tables by qualified name, publications, subscriptions, expected slot names and sequence positions.
2. Stop migrations and application writes. Wait for a committed marker on every intended destination and drain the registration and DDL backlog. Save the [status and schema reports](operations.md#check-one-node) and representative rows, including stored generated values, historical backfills and sequence-generated IDs.
3. Prepare a tested restore point. For a PostgreSQL major upgrade, verify extension availability on the target release and run the target release's `pg_upgrade --check` using the planned source and destination configuration. Review that release's logical replication upgrade prerequisites. Stop if a required slot or subscription cannot be preserved or reconstructed from a verified snapshot.
4. Install compatible extension binaries on all nodes and restart with the extension preloaded. This repository ships SQL version 1.0. Run an SQL extension update only when the target distribution supplies an applicable update path.
5. Before allowing writes, compare the registrations, schemas, rows and sequence positions to the baseline. Verify the expected outgoing slots, incoming subscriptions, READY mappings and replication progress on each hop. Resolve any missing WAL or registration before resuming.
6. In the rehearsal, migrate a representative table with a constant default, insert a row using that default and update an existing row. Verify the backfill, new values, index validity and next sequence-generated key on each intended destination. Check that apply errors and missing updates did not increase. Practice restoring the previous build and data from the restore point if any check fails.

## Compare PostgreSQL regression syntax

After a full in-tree test run on Linux, run the same comparison as CI from the Git checkout in `contrib/pg_ddlsync`.

```sh
python3 .github/regress/check.py
```

The check uses the PostgreSQL build, its temporary installation and the node logs left by `make check`. It compiles test helpers in a temporary directory, splits the scheduled core SQL and logged client batches with the psql lexer and parses table and index DDL in a disposable instance. It substitutes an empty string for quoted psql literal variables. It never executes the extracted statements. CI reports any missing syntax and an upstream source file.

CI compares table and index subcommands, selected creation features, index methods, constraint kinds in ALTER commands, and targets of rename, comment, schema moves and drops. It checks explicit built-in column types and groups arrays by element type. Declared array dimensions are checked separately from the element type.

For each multi-action `ALTER TABLE`, CI checks both the set of actions and their exact order including repetitions. Dropping two columns and dropping three share the same one-element set but count as different sequences. It distinguishes DROP DEFAULT, SET DEFAULT, literal SET DEFAULT NULL and ALTER TYPE with or without USING, including their positions in combined commands. Other expression details require behavioral tests.

The comparison includes setup, local actions and expected rejections. It skips unparseable input, SQL inside procedural code, inferred types, and statements absent from the logs. Use the [test matrix](../TEST_MATRIX.md) to verify behavior, including historical rows, transaction rollback and the next write. A full syntax match alone cannot demonstrate replay correctness.
