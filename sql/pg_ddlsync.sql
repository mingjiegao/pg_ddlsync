-- Preloading must not affect databases without the extension.
CREATE SCHEMA ddlsync;
CREATE TABLE ddlsync.ddl_channel (id int);
CREATE PUBLICATION unrelated FOR TABLE ddlsync.ddl_channel;
DROP PUBLICATION unrelated;
DROP TABLE ddlsync.ddl_channel;
DROP SCHEMA ddlsync;

CREATE EXTENSION pg_ddlsync;

-- Verify channel TableAM, heap TOAST, metadata registry, and auto-created p_ddl
SELECT am.amname AS channel_am, tam.amname AS toast_am
FROM pg_class c
JOIN pg_am am ON am.oid = c.relam
JOIN pg_class tc ON tc.oid = c.reltoastrelid
JOIN pg_am tam ON tam.oid = tc.relam
WHERE c.oid = 'ddlsync.ddl_channel'::regclass;

SELECT pubname, schemaname, tablename
FROM pg_publication_tables
WHERE pubname = 'p_ddl';

CREATE SCHEMA app;
CREATE SCHEMA other;
CREATE PUBLICATION p_biz;

-- Unregistered tables in the same schema are 100% unrestricted
CREATE TABLE app.unregistered_ctas AS SELECT 1 AS id, 'free' AS tag;
CREATE INDEX idx_unreg ON app.unregistered_ctas (tag);
ALTER TABLE app.unregistered_ctas SET SCHEMA other;
DROP TABLE other.unregistered_ctas;

-- Validation guards on ddlsync.register_table:
CREATE TYPE app.order_status AS ENUM ('new', 'paid', 'closed');
CREATE TABLE app.orders (
    id         serial PRIMARY KEY,
    code       text UNIQUE NOT NULL,
    balance    int DEFAULT -5,
    note       text DEFAULT 'a\n',
    created_at timestamptz NOT NULL DEFAULT now()
);

-- 1. Reject unpublished table
SELECT ddlsync.register_table('app.orders');

-- 2. FOR ALL TABLES (both CREATE and ALTER SET ALL TABLES) automatically
--    excludes internal ddlsync tables, while explicit publication is rejected
CREATE PUBLICATION p_all_auto FOR ALL TABLES;
SELECT count(*) AS internal_in_pub
FROM pg_publication_tables
WHERE pubname = 'p_all_auto' AND schemaname = 'ddlsync';
DROP PUBLICATION p_all_auto;

CREATE PUBLICATION p_set_all;
ALTER PUBLICATION p_set_all SET ALL TABLES;
SELECT count(*) AS internal_in_set_all
FROM pg_publication_tables
WHERE pubname = 'p_set_all' AND schemaname = 'ddlsync';
DROP PUBLICATION p_set_all;

CREATE PUBLICATION invalid_explicit FOR TABLE ddlsync.managed_tables;

-- 3. Transactional registration rolls back cleanly on ROLLBACK
INSERT INTO app.orders (code) VALUES ('existing_row');
ALTER PUBLICATION p_biz ADD TABLE app.orders;
BEGIN;
SELECT ddlsync.register_table('app.orders');
SELECT count(*) AS managed_in_tx FROM ddlsync.managed_tables;
ROLLBACK;
SELECT count(*) AS managed_after_rollback FROM ddlsync.managed_tables;

-- Pre-populated published table registers cleanly (including inside DO blocks)
DO $$
BEGIN
    PERFORM ddlsync.register_table('app.orders');
END
$$;
SELECT relid::regclass FROM ddlsync.managed_tables;

-- Reject duplicate registration
SELECT ddlsync.register_table('app.orders');

-- Supported tracked DDLs on registered table (including custom ENUM & DO blocks)
ALTER TABLE app.orders
    ADD COLUMN amount int DEFAULT 10,
    ADD COLUMN qty int NOT NULL DEFAULT 1,
    ADD COLUMN status app.order_status NOT NULL DEFAULT 'new',
    ADD COLUMN line_total int GENERATED ALWAYS AS (amount * qty) STORED,
    ADD CONSTRAINT chk_qty_pos CHECK (qty > 0);

ALTER TABLE app.orders
    ALTER COLUMN balance TYPE bigint,
    ALTER COLUMN balance SET DEFAULT 20,
    ALTER COLUMN note SET NOT NULL;

ALTER TABLE app.orders ALTER COLUMN note DROP NOT NULL;
ALTER TABLE app.orders ALTER COLUMN balance DROP DEFAULT;
ALTER TABLE app.orders ALTER COLUMN line_total SET EXPRESSION AS (amount * qty * 2);
ALTER TABLE app.orders ALTER COLUMN line_total DROP EXPRESSION;
ALTER TABLE app.orders RENAME CONSTRAINT chk_qty_pos TO chk_qty_valid;
ALTER TABLE app.orders DROP CONSTRAINT chk_qty_valid;
ALTER TABLE app.orders DROP COLUMN line_total;

CREATE INDEX idx_orders_code_lower ON app.orders (lower(code)) WHERE qty > 0;
ALTER INDEX app.idx_orders_code_lower RENAME TO idx_orders_code_norm;
COMMENT ON TABLE app.orders IS 'Order table';
COMMENT ON COLUMN app.orders.code IS 'Unique order code';
COMMENT ON INDEX app.idx_orders_code_norm IS 'Normalized code index';
DROP INDEX app.idx_orders_code_norm;
ALTER TABLE app.orders REPLICA IDENTITY FULL;
ALTER TABLE app.orders REPLICA IDENTITY DEFAULT;

DO $$
BEGIN
    ALTER TABLE app.orders RENAME COLUMN amount TO total;
END
$$;
ALTER TABLE app.orders RENAME TO sales;

-- Set A operational DDLs (autovacuum/fillfactor, statistics, storage, RLS)
-- pass through locally on publisher without error or channel noise;
-- mixed A + B in one ALTER TABLE emits only Set B!
ALTER TABLE app.sales
    SET (fillfactor = 85, autovacuum_vacuum_scale_factor = 0.05),
    ALTER COLUMN code SET STATISTICS 200,
    ALTER COLUMN note SET STORAGE EXTERNAL,
    ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.sales RESET (fillfactor);

-- Set C blacklist DDLs on registered table & internal schema/p_ddl guards
ALTER TABLE app.sales SET SCHEMA other;
ALTER TABLE app.sales SET UNLOGGED;
ALTER TABLE app.sales ALTER COLUMN total TYPE int USING total::int;
ALTER TABLE app.sales ADD COLUMN bad_fk int REFERENCES app.sales(id);
DROP SCHEMA app CASCADE;
ALTER SCHEMA ddlsync RENAME TO ddlsync_moved;
DROP SCHEMA ddlsync;
ALTER PUBLICATION p_ddl RENAME TO p_ddl_moved;
DROP PUBLICATION p_ddl;

-- Business publications remain freely manageable by the user
ALTER PUBLICATION p_biz RENAME TO p_biz_renamed;
ALTER PUBLICATION p_biz_renamed RENAME TO p_biz;

CREATE TABLE app.extra (id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE app.extra;
SELECT ddlsync.register_table('app.extra');
DROP TABLE app.sales, app.extra;

-- Verify unregister_table stops DDL tracking while leaving publication intact
SELECT ddlsync.unregister_table('app.extra');
SELECT relid::regclass FROM ddlsync.managed_tables;
-- Once unregistered, arbitrary DDL is allowed on app.extra
ALTER TABLE app.extra SET SCHEMA other;
DROP TABLE other.extra;

-- Supported single-table DROP TABLE RESTRICT on registered app.sales
DROP TABLE app.sales;
SELECT count(*) AS remaining_managed FROM ddlsync.managed_tables;

\pset format unaligned
SELECT protocol_version, op_type, schema_name, table_name, pub_names, ddl_sql
FROM ddlsync.ddl_channel
ORDER BY ctid;
\pset format aligned

DELETE FROM ddlsync.ddl_channel;
SELECT count(*) FROM ddlsync.ddl_channel;

DROP PUBLICATION p_biz;
DROP SCHEMA app, other CASCADE;
DROP EXTENSION pg_ddlsync;

-- Verify clean re-installation when p_ddl and schema ddlsync already exist
CREATE EXTENSION pg_ddlsync;
DROP EXTENSION pg_ddlsync;
DROP PUBLICATION p_ddl;
DROP SCHEMA ddlsync;

