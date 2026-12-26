-- Run on each node. Incoming and outgoing positions belong to different streams.
\set ON_ERROR_STOP on
\set QUIET on
\pset null 'unknown'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog;

-- pg_ddlsync allows at most one incoming channel subscription per database.
SELECT coalesce((
    SELECT oid FROM pg_subscription
    WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
      AND 'p_ddl' = ANY (subpublications)
), 0) AS subid \gset ddlsync_

SELECT s.subname AS subscription,
       CASE WHEN s.oid IS NULL THEN 'no incoming channel'
            WHEN NOT s.subenabled THEN 'disabled'
            WHEN w.pid IS NULL THEN 'stopped'
            WHEN a.wait_event_type = 'Lock' THEN 'waiting for lock'
            ELSE 'running' END AS worker,
       s.subpublications AS requested, w.received_lsn, o.remote_lsn AS applied_lsn,
       e.apply_error_count, e.sync_table_error_count, e.confl_update_missing
FROM (VALUES (:ddlsync_subid::oid)) AS incoming(id)
LEFT JOIN pg_subscription s ON s.oid = incoming.id
LEFT JOIN pg_stat_subscription w ON w.subid = s.oid AND w.worker_type = 'apply'
LEFT JOIN pg_stat_activity a ON a.pid = w.pid
LEFT JOIN pg_stat_subscription_stats e ON e.subid = s.oid
LEFT JOIN pg_replication_origin_status o ON o.external_id = 'pg_' || s.oid;

WITH targets AS (
    SELECT 'ddlsync.ddl_channel'::regclass::oid AS relid, NULL::timestamptz AS registered_at
    UNION ALL
    SELECT relid, registered_at FROM ddlsync.managed_tables
)
SELECT t.relid::regclass AS relation, t.registered_at,
       CASE WHEN c.oid IS NULL THEN 'missing relation'
            WHEN :ddlsync_subid = 0 THEN 'local only'
            WHEN r.srrelid IS NULL THEN 'missing mapping'
            WHEN r.srsubstate = 'r' THEN 'ready'
            ELSE 'sync pending (' || r.srsubstate::text || ')' END AS mapping,
       coalesce(array_agg(p.pubname ORDER BY p.pubname)
                FILTER (WHERE p.pubname IS NOT NULL), '{}') AS local_publications
FROM targets t
LEFT JOIN pg_class c ON c.oid = t.relid
LEFT JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_publication_tables p ON p.schemaname = n.nspname AND p.tablename = c.relname
LEFT JOIN pg_subscription_rel r ON r.srsubid = :ddlsync_subid AND r.srrelid = t.relid
GROUP BY t.relid, t.registered_at, c.oid, r.srrelid, r.srsubstate
ORDER BY t.registered_at NULLS FIRST, t.relid::regclass::text;

-- Binary regclass values carry publisher OIDs even when local names differ.
SELECT s.subname AS subscription, a.attrelid::regclass AS relation, a.attname AS column_name,
       'binary regclass uses publisher OIDs. Check references and consider binary=false' AS warning
FROM pg_subscription s
JOIN pg_subscription_rel r ON r.srsubid = s.oid
JOIN pg_attribute a ON a.attrelid = r.srrelid
WHERE s.oid = :ddlsync_subid AND s.subbinary
  AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated = ''
  AND a.atttypid IN ('regclass'::regtype, 'regclass[]'::regtype)
ORDER BY 2, 3;

SELECT slot_name, active, state, confirmed_flush_lsn, replay_lsn, wal_status
FROM pg_replication_slots
LEFT JOIN pg_stat_replication ON pid = active_pid
WHERE database = current_database() AND plugin = 'pgoutput'
ORDER BY slot_name;
COMMIT;
