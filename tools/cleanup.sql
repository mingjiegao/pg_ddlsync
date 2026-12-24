-- Preview by default. Add -v apply=on to remove local channel history.
\set ON_ERROR_STOP on
\set QUIET on
\if :{?retention}
\else
    \set retention '7 days'
\endif
\if :{?apply}
\else
    \set apply off
\endif

-- Check the actual cutoff too. Calendar months can have different lengths.
SELECT current_timestamp - keep AS cutoff,
       isfinite(keep) AND keep > interval '0'
           AND current_timestamp - keep < current_timestamp AS valid
FROM (VALUES (:'retention'::interval)) AS policy(keep) \gset ddlsync_

\if :ddlsync_valid
\else
    DO $$ BEGIN RAISE EXCEPTION 'retention must be finite and positive with a cutoff in the past'; END $$;
\endif

\if :apply
    DELETE FROM ddlsync.ddl_channel WHERE stored_at < :'ddlsync_cutoff';
    \echo Deleted :ROW_COUNT channel rows older than :ddlsync_cutoff
\else
    SELECT :'ddlsync_cutoff' AS cutoff, count(*) AS eligible
    FROM ddlsync.ddl_channel WHERE stored_at < :'ddlsync_cutoff';
\endif
