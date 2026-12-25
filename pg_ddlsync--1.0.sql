/* contrib/pg_ddlsync/pg_ddlsync--1.0.sql */

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION pg_ddlsync" to load this file. \quit

CREATE FUNCTION ddlsync.ddlsync_tableam_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME', 'ddlsync_tableam_handler'
LANGUAGE C STRICT;

CREATE ACCESS METHOD ddlsync_am TYPE TABLE HANDLER ddlsync.ddlsync_tableam_handler;

-- Transport channel table (uses ddlsync_am symmetrically on all nodes)
CREATE TABLE ddlsync.ddl_channel (
    protocol_version smallint    NOT NULL,
    origin_node      text        NOT NULL,
    event_id         uuid        NOT NULL,
    op_type          text        NOT NULL,
    schema_name      text        NOT NULL,
    table_name       text        NOT NULL,
    pub_names        text[]      NOT NULL,
    ddl_sql          text        NOT NULL,
    stored_at        timestamptz NOT NULL
) USING ddlsync_am;

-- Metadata registry of explicitly managed tables on this node
CREATE TABLE ddlsync.managed_tables (
    relid         regclass    PRIMARY KEY,
    registered_at timestamptz NOT NULL DEFAULT now()
);

-- regclass stores OIDs locally but COPY writes qualified names in pg_dump.
-- Only registrations are configuration. Never restore historical channel rows.
SELECT pg_catalog.pg_extension_config_dump('ddlsync.managed_tables', '');

-- Cover FOR ALL TABLES publications created before the extension.
CREATE FUNCTION ddlsync._exclude_internal_tables() RETURNS void
AS 'MODULE_PATHNAME', 'ddlsync_exclude_internal_tables'
LANGUAGE C;

SELECT ddlsync._exclude_internal_tables();
DROP FUNCTION ddlsync._exclude_internal_tables();

-- The install salt distinguishes clusters initialized from the same data directory.
DO $$
DECLARE
    nid text := pg_catalog.gen_random_uuid()::text;
BEGIN
    EXECUTE pg_catalog.format(
        'CREATE FUNCTION ddlsync._node_salt() RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS %L',
        'SELECT ' || pg_catalog.quote_literal(nid) || '::text'
    );
END;
$$;

CREATE FUNCTION ddlsync.local_node_id() RETURNS text
AS 'MODULE_PATHNAME', 'ddlsync_local_node_id'
LANGUAGE C STABLE PARALLEL SAFE;

-- Dedicated insert-only publication for the DDL channel (idempotent if
-- re-installed after DROP EXTENSION, since PostgreSQL publications cannot
-- belong to extensions).
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_publication WHERE pubname = 'p_ddl') THEN
        CREATE PUBLICATION p_ddl FOR TABLE ddlsync.ddl_channel WITH (publish = 'insert');
    ELSE
        ALTER PUBLICATION p_ddl SET TABLE ddlsync.ddl_channel;
        ALTER PUBLICATION p_ddl SET (publish = 'insert');
    END IF;
END;
$$;

-- Track incremental DDL changes on an already-published, ready table.
CREATE FUNCTION ddlsync.register_table(
    target_table regclass
) RETURNS void
AS 'MODULE_PATHNAME', 'ddlsync_register_table'
LANGUAGE C STRICT;

-- Stop tracking DDL changes on a managed table (leaves publications & data untouched).
CREATE FUNCTION ddlsync.unregister_table(
    target_table regclass
) RETURNS void
AS 'MODULE_PATHNAME', 'ddlsync_unregister_table'
LANGUAGE C STRICT;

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
