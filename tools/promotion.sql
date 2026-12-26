-- Read-only check on a physical standby, once for each expected logical slot.
-- Use the old publisher's node ID, final WAL flush LSN and confirmed slot LSN.
\set ON_ERROR_STOP on
BEGIN READ ONLY;
SET LOCAL search_path = pg_catalog;
WITH progress AS (
    SELECT pg_is_in_recovery() AS standby, pg_last_wal_replay_lsn() AS replay_lsn,
           ddlsync.local_node_id() AS node_id, :'target_lsn'::pg_lsn AS target_lsn,
           :'slot_lsn'::pg_lsn AS expected_lsn
)
SELECT CASE
         WHEN NOT standby THEN 'not a standby'
         WHEN node_id IS DISTINCT FROM :'node_id' THEN 'different publisher'
         WHEN expected_lsn > target_lsn OR expected_lsn = '0/0' THEN 'invalid positions'
         WHEN s.slot_name IS NULL THEN 'missing slot'
         WHEN NOT s.synced OR NOT s.failover OR s.temporary OR s.plugin <> 'pgoutput'
              OR s.invalidation_reason IS NOT NULL OR s.restart_lsn IS NULL
              OR s.wal_status NOT IN ('reserved', 'extended') OR s.wal_status IS NULL
              THEN 'unusable slot'
         WHEN s.confirmed_flush_lsn IS DISTINCT FROM expected_lsn THEN 'slot position mismatch'
         WHEN replay_lsn IS NULL OR replay_lsn < target_lsn THEN 'replay behind'
         ELSE 'positions match'
       END AS result,
       :'slot' AS slot_name, s.confirmed_flush_lsn, expected_lsn, replay_lsn, target_lsn
FROM progress LEFT JOIN pg_replication_slots s
  ON s.slot_name = :'slot' AND s.database = current_database();
COMMIT;
