/* contrib/pg_ddlsync/pg_ddlsync--1.0--1.1.sql */

\echo Use "ALTER EXTENSION pg_ddlsync UPDATE TO '1.1'" to load this file. \quit

-- Check the streams leaving this node, including a relay in a cascade.
CREATE FUNCTION ddlsync.check_downstream(target_table regclass)
RETURNS boolean
AS 'MODULE_PATHNAME', 'ddlsync_check_downstream'
LANGUAGE C STRICT;

-- Send current metadata to new subscribers without removing a registration.
CREATE FUNCTION ddlsync.refresh_table(target_table regclass)
RETURNS void
AS 'MODULE_PATHNAME', 'ddlsync_refresh_table'
LANGUAGE C STRICT;
