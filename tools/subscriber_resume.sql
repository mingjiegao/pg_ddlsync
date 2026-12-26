-- Run on the promoted subscriber before enabling its original subscription.
-- Supply the paused subscriber's evidence from docs/operations.md.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog;

-- target_lsn is local WAL on the old subscriber. origin_lsn is upstream
-- progress recorded by that subscriber. Only compare like positions.
WITH evidence AS (
    SELECT :'target_lsn'::pg_lsn AS cutoff, :'origin_lsn'::pg_lsn AS applied,
           pg_last_wal_replay_lsn() AS replayed
), result AS (
    SELECT CASE
        WHEN pg_is_in_recovery() THEN 'still a standby'
        WHEN ddlsync.local_node_id() IS DISTINCT FROM :'node_id' THEN 'different subscriber'
        WHEN s.oid IS NULL OR s.subslotname::text IS DISTINCT FROM :'slot'
             OR NOT ('p_ddl' = ANY(s.subpublications)) THEN 'different subscription or slot'
        WHEN s.subenabled OR EXISTS (SELECT FROM pg_stat_subscription
             WHERE subid = s.oid AND pid IS NOT NULL) THEN 'subscription must be stopped'
        WHEN cutoff = '0/0' OR applied = '0/0' THEN 'invalid positions'
        WHEN replayed IS NULL OR replayed < cutoff THEN 'physical replay behind cutoff'
        WHEN o.remote_lsn IS DISTINCT FROM applied THEN 'subscription origin mismatch'
        WHEN EXISTS (
            SELECT FROM pg_subscription_rel WHERE srsubid = s.oid AND srsubstate <> 'r'
        ) OR EXISTS (
            SELECT 'ddlsync.ddl_channel'::regclass
            UNION ALL SELECT relid FROM ddlsync.managed_tables
            EXCEPT SELECT srrelid FROM pg_subscription_rel WHERE srsubid = s.oid
        ) THEN 'missing or unfinished table mapping'
    END AS reason
    FROM evidence
    LEFT JOIN pg_subscription s ON s.oid = :'subid'::oid
      AND s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
    LEFT JOIN pg_replication_origin_status o ON o.external_id = 'pg_' || s.oid
)
SELECT reason IS NULL AS ready, reason FROM result \gset resume_
\if :resume_ready
    \echo subscriber positions and mappings match
\else
    \warn :resume_reason
    DO $$ BEGIN RAISE EXCEPTION 'subscriber resume check failed'; END $$;
\endif
COMMIT;
