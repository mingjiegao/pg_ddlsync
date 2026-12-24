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
