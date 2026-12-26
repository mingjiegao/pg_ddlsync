# Copyright (c) 2026, PostgreSQL Global Development Group

# Failure, guardrail, rollback, and subscriber error-recovery tests for pg_ddlsync:
# - Registration & unregistration guard rejections
# - Publisher transaction ROLLBACK and SAVEPOINT subtransaction rollback safety
# - Fail-closed rejection of unsupported / bypass DDLs on registered tables
# - Subscriber local DDL protection & subscription option guards
# - Subscriber apply failure & zero-loss auto-recovery after resolving conflict
# - Subscriber disable_on_error + ALTER SUBSCRIPTION ... SKIP (lsn = ...) recovery
# - Origin loop detection & malformed channel payload rejection

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use t::DDLSync qw(wait_channel);
use Test::More;

sub init_ddlsync_node
{
	my ($name) = @_;
	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->init(allows_streaming => 'logical');
	$node->append_conf(
		'postgresql.conf', qq(
shared_preload_libraries = 'pg_ddlsync'
wal_retrieve_retry_interval = 200ms
));
	$node->start;
	$node->safe_psql('postgres', "CREATE EXTENSION pg_ddlsync");
	return $node;
}

sub expect_psql_error
{
	my ($node, $sql, $pattern, $test_name) = @_;
	my $id = $test_name =~ s/^([A-Z]+-\d+\.[a-z0-9-]+) // ? $1 : undef;
	my $state = q{
SELECT relid, registered_at FROM ddlsync.managed_tables ORDER BY 1;
SELECT count(*) FROM ddlsync.ddl_channel;
SELECT subname, subpublications, subenabled FROM pg_subscription ORDER BY subname};
	$state .= "\n\\set table app.items\n\\i tools/schema.sql" if $id && $id =~ /^MIX-14\./;
	my $before = $node->safe_psql('postgres', $state) if $id;
	my ($ret, $stdout, $stderr) = $node->psql('postgres', $sql);
	isnt($ret, 0, $id ? "$id\@reject $test_name" : "$test_name: command failed as expected");
	like($stderr, $pattern, $id ? "$id\@error diagnostic" : "$test_name: error message matches");
	is($node->safe_psql('postgres', $state), $before, "$id\@unchanged no partial changes") if $id;
}

my $node_pub = init_ddlsync_node('pub');
my $node_sub = init_ddlsync_node('sub');

my $pub_connstr = $node_pub->connstr . ' dbname=postgres';

$node_pub->safe_psql(
	'postgres', q{
CREATE SCHEMA app;
CREATE SCHEMA other;
CREATE TABLE app.items (
    id   serial PRIMARY KEY,
    name text NOT NULL,
    qty  int NOT NULL DEFAULT 1
);
CREATE TABLE app.unpublished_tbl (id int PRIMARY KEY);
CREATE PUBLICATION p_biz FOR TABLE app.items;
});

$node_sub->safe_psql(
	'postgres', q{
CREATE SCHEMA app;
CREATE TABLE app.items (
    id   serial PRIMARY KEY,
    name text NOT NULL,
    qty  int NOT NULL DEFAULT 1
);
});

# Reject register_table before any ready logical replication slot exists
expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.items')",
	qr/no ready logical replication slot found/,
	'JOIN-06.no-ready-slot reject register_table before subscription slot exists');

# -------------------------------------------------------------------------
# 1. Subscription creation & option guard failures on subscriber
# -------------------------------------------------------------------------
expect_psql_error(
	$node_sub,
	"CREATE SUBSCRIPTION sub_bad_parallel CONNECTION '$pub_connstr' PUBLICATION p_ddl, p_biz WITH (streaming = parallel)",
	qr/streaming must be off on a pg_ddlsync subscription/,
	'START-06.streaming-parallel reject explicit streaming = parallel');

expect_psql_error(
	$node_sub,
	"CREATE SUBSCRIPTION sub_bad_stream CONNECTION '$pub_connstr' PUBLICATION p_ddl, p_biz WITH (streaming = on)",
	qr/streaming must be off on a pg_ddlsync subscription/,
	'START-06.streaming-on reject streaming = on');

expect_psql_error(
	$node_sub,
	"CREATE SUBSCRIPTION sub_bad_2pc CONNECTION '$pub_connstr' PUBLICATION p_ddl, p_biz WITH (two_phase = on, streaming = off)",
	qr/two_phase = true is not supported on a pg_ddlsync subscription/,
	'START-06.two-phase-on reject two_phase = on');

# Start as a native subscription (default streaming = parallel), verify ADD PUBLICATION p_ddl
# requires streaming = off first, then attach p_ddl online cleanly!
$node_sub->safe_psql(
	'postgres', qq{
CREATE SUBSCRIPTION sub_fail
    CONNECTION '$pub_connstr'
    PUBLICATION p_biz;
});
$node_sub->wait_for_subscription_sync($node_pub, 'sub_fail');

expect_psql_error(
	$node_sub,
	"ALTER SUBSCRIPTION sub_fail ADD PUBLICATION p_ddl",
	qr/streaming must be off before attaching p_ddl/,
	'reject attaching p_ddl while existing subscription still has streaming = parallel');

$node_sub->safe_psql('postgres',
	"ALTER SUBSCRIPTION sub_fail SET (streaming = off)");
$node_sub->safe_psql('postgres',
	"ALTER SUBSCRIPTION sub_fail ADD PUBLICATION p_ddl");
wait_channel($node_pub, $node_sub, 'sub_fail');

expect_psql_error(
	$node_sub,
	"ALTER SUBSCRIPTION sub_fail SET (streaming = parallel)",
	qr/streaming must remain off on a pg_ddlsync subscription/,
	'reject re-enabling streaming = parallel on managed subscription');

expect_psql_error(
	$node_sub,
	"CREATE SUBSCRIPTION sub_dup CONNECTION '$pub_connstr' PUBLICATION p_ddl, p_biz WITH (streaming = off)",
	qr/only one incoming pg_ddlsync subscription is supported per database/,
	'START-06.second-incoming-ddl reject second incoming pg_ddlsync subscription');

# -------------------------------------------------------------------------
# 2. Registration & unregistration guard failures on publisher
# -------------------------------------------------------------------------
# Reject unpublished table
expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.unpublished_tbl')",
	qr/table "app\.unpublished_tbl" is not published in any publication/,
	'JOIN-06.unpublished reject unpublished table in register_table');

$node_pub->safe_psql('postgres', q{
ALTER PUBLICATION p_biz ADD TABLE app.unpublished_tbl;
SELECT ddlsync.register_table('app.unpublished_tbl');
INSERT INTO app.unpublished_tbl VALUES (1)});
$node_pub->wait_for_catchup('sub_fail');
is($node_sub->safe_psql('postgres', 'SELECT * FROM app.unpublished_tbl'),
	'1', 'JOIN-06.unpublished@retry enrollment succeeds after adding the table to the publication');
$node_pub->safe_psql('postgres', 'DROP TABLE app.unpublished_tbl');
$node_pub->wait_for_catchup('sub_fail');

# Reject when a logical replication slot is inactive / disabled
$node_sub->safe_psql('postgres', "ALTER SUBSCRIPTION sub_fail DISABLE");
$node_pub->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sub_fail'"
);
expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.items')",
	qr/logical replication slot "sub_fail" is not ready/,
	'JOIN-06.inactive-slot reject register_table when replication slot is not ready');
$node_sub->safe_psql('postgres', "ALTER SUBSCRIPTION sub_fail ENABLE");
$node_pub->wait_for_catchup('sub_fail');

# Reject when a concurrent subscriber connection is initializing (WALSNDSTATE_STARTUP)
my $init_walsnd = $node_pub->background_psql(
	'postgres',
	on_error_stop => 0,
	replication => 'database');
$node_pub->poll_query_until('postgres',
	"SELECT count(*) > 0 FROM pg_stat_replication WHERE state = 'startup'");
expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.items')",
	qr/subscriber connection .* is not yet in streaming state/,
	'reject register_table while concurrent subscriber connection is in startup state');
$init_walsnd->quit;
$node_pub->poll_query_until('postgres',
	"SELECT count(*) = 0 FROM pg_stat_replication WHERE state = 'startup'");

# Transactional registration rollback leaves both publisher & subscriber untouched
$node_pub->safe_psql(
	'postgres', q{
BEGIN;
  SELECT ddlsync.register_table('app.items');
ROLLBACK;
});
is($node_pub->safe_psql('postgres', "SELECT count(*) FROM ddlsync.managed_tables"),
	'0', 'aborted register_table rolled back cleanly on publisher');

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('ddlsync.managed_tables')",
	qr/cannot manage pg_ddlsync internal tables/,
	'reject registering internal extension table');

# Exercise the two publication restrictions independently.
$node_pub->safe_psql('postgres', 'CREATE TABLE app.filtered_tbl (id int PRIMARY KEY, v text)');
for my $case (
	['JOIN-07.row-filter', 'WHERE (id > 0)'],
	['JOIN-07.column-list', '(id)'],
	['JOIN-07.combined-filter', '(id) WHERE (id > 0)'])
{
	my ($name, $clause) = @$case;
	$node_pub->safe_psql('postgres',
		"CREATE PUBLICATION p_filtered FOR TABLE app.filtered_tbl $clause");
	expect_psql_error(
		$node_pub,
		"SELECT ddlsync.register_table('app.filtered_tbl')",
		qr/has a row filter or column list on table "app\.filtered_tbl"/,
		"$name rejects a partial publication");
	$node_pub->safe_psql('postgres', "DROP PUBLICATION p_filtered");
}

# Privilege check (non-superuser rejected)
$node_pub->safe_psql('postgres', "CREATE ROLE ddlsync_unpriv LOGIN");
my ($uret, $uout, $uerr) = $node_pub->psql(
	'postgres',
	"SELECT ddlsync.register_table('app.items')",
	extra_params => [ '-U', 'ddlsync_unpriv' ]);
isnt($uret, 0, 'non-superuser register_table failed');
like($uerr, qr/permission denied|only a superuser/,
	'non-superuser rejected');

# Unsupported table kinds & constraints (FK/deferrable) rejected at registration;
# inactive physical slots or pgoutput slots in other databases do NOT block register_table!
$node_pub->safe_psql('template1',
	"SELECT pg_create_logical_replication_slot('other_db_slot', 'pgoutput')");
$node_pub->safe_psql(
	'postgres', q{
SELECT pg_create_physical_replication_slot('phys_standby_slot');
CREATE UNLOGGED TABLE app.bad_unlogged (id int PRIMARY KEY);
CREATE TABLE app.bad_part (id int) PARTITION BY RANGE (id);
CREATE TABLE app.bad_parent (id int PRIMARY KEY);
CREATE TABLE app.bad_child () INHERITS (app.bad_parent);
CREATE TABLE app.bad_zerocol ();
CREATE FOREIGN DATA WRAPPER dummy;
CREATE SERVER local_dummy FOREIGN DATA WRAPPER dummy;
CREATE FOREIGN TABLE app.bad_foreign (id int) SERVER local_dummy;

CREATE PUBLICATION p_bad_candidates FOR TABLE
    app.bad_part, app.bad_child, app.bad_zerocol;
});

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.bad_unlogged')",
	qr/is not published|ordinary permanent heap table/,
	'JOIN-07.unlogged reject UNLOGGED table');

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.bad_part')",
	qr/ordinary permanent heap table/,
	'JOIN-07.partitioned reject partitioned table');

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.bad_child')",
	qr/ordinary permanent heap table/,
	'JOIN-07.inherited reject inherited table');

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.bad_zerocol')",
	qr/zero-column tables are not supported/,
	'JOIN-07.zero-column reject zero-column table');

expect_psql_error(
	$node_pub,
	"CREATE TEMP TABLE bad_temp (id int); SELECT ddlsync.register_table('bad_temp')",
	qr/is not published|ordinary permanent heap table|cannot be managed/,
	'JOIN-07.temporary rejects a temporary table');

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.bad_foreign')",
	qr/is not published|ordinary permanent heap table/,
	'JOIN-07.foreign rejects a foreign table');

# A failed enrollment must leave both existing data and constraints intact.
for my $case (
	['foreign-key', 'FOREIGN KEY (v) REFERENCES app.bad_parent(id)'],
	['exclusion', 'EXCLUDE USING btree (v WITH =)'],
	['deferrable', 'UNIQUE (v) DEFERRABLE'])
{
	my ($name, $constraint) = @$case;
	$node_pub->safe_psql('postgres', qq{
CREATE TABLE app.restricted (id int PRIMARY KEY, v int, CONSTRAINT bad $constraint);
INSERT INTO app.restricted VALUES (1, NULL);
ALTER PUBLICATION p_bad_candidates ADD TABLE app.restricted});
	my $snapshot = q{
SELECT id, v IS NULL, pg_get_constraintdef(oid)
FROM app.restricted CROSS JOIN pg_constraint
WHERE conrelid = 'app.restricted'::regclass AND conname = 'bad'};
	my $before = $node_pub->safe_psql('postgres', $snapshot);
	expect_psql_error($node_pub, "SELECT ddlsync.register_table('app.restricted')",
		qr/constraint "bad".* is not supported/, "JOIN-08.$name rejects enrollment");
	is($node_pub->safe_psql('postgres', $snapshot), $before,
		"JOIN-08.$name\@rows rejection preserves existing rows and constraints");
	$node_pub->safe_psql('postgres', 'DROP TABLE app.restricted');
}

expect_psql_error(
	$node_pub,
	"SELECT ddlsync.unregister_table('app.items')",
	qr/is not registered in pg_ddlsync/,
	'reject unregistering an unregistered table');

is($node_pub->safe_psql('postgres', 'SELECT count(*) FROM ddlsync.managed_tables'),
	'0', 'none of the rejected tables was registered');

# Register valid app.items (even with pre-existing rows!)
$node_pub->safe_psql('postgres',
	"INSERT INTO app.items (name, qty) VALUES ('existing_before_reg', 5)");
$node_pub->wait_for_catchup('sub_fail');

$node_pub->safe_psql('postgres', "SELECT ddlsync.register_table('app.items')");
$node_pub->wait_for_catchup('sub_fail');

my $registrations = q{SELECT relid, registered_at FROM ddlsync.managed_tables ORDER BY 1};
my @peers = ($node_pub, $node_sub);
my @before = map { $_->safe_psql('postgres', $registrations) } @peers;
expect_psql_error(
	$node_pub,
	"SELECT ddlsync.register_table('app.items')",
	qr/already registered in pg_ddlsync/,
	'JOIN-11.duplicate reject duplicate registration');

expect_psql_error(
	$node_sub,
	"SELECT ddlsync.register_table('app.items')",
	qr/cannot call ddlsync\.register_table on a subscriber/,
	'JOIN-11.subscriber reject register_table on subscriber');

is_deeply([map { $_->safe_psql('postgres', $registrations) } @peers],
	\@before, 'duplicate and subscriber attempts preserve registrations and timestamps');

# -------------------------------------------------------------------------
# 3. Full transaction ROLLBACK and SAVEPOINT subtransaction rollback safety
# -------------------------------------------------------------------------
$node_pub->safe_psql(
	'postgres', q{
BEGIN;
  INSERT INTO app.items (name, qty) VALUES ('rolled_back_item', 99);
  ALTER TABLE app.items ADD COLUMN ghost_col int DEFAULT 1;
  CREATE INDEX idx_ghost ON app.items (ghost_col);
ROLLBACK;
});

# Subtransaction SAVEPOINT: roll back inner DDL + DML while committing outer!
$node_pub->safe_psql(
	'postgres', q{
BEGIN;
  INSERT INTO app.items (name, qty) VALUES ('outer_before', 10);
  SAVEPOINT sp_ddl;
    ALTER TABLE app.items ADD COLUMN subxact_aborted_col int DEFAULT 77;
    INSERT INTO app.items (name, qty, subxact_aborted_col) VALUES ('inner_aborted', 20, 88);
  ROLLBACK TO SAVEPOINT sp_ddl;
  ALTER TABLE app.items ADD COLUMN tag text DEFAULT 'valid';
  INSERT INTO app.items (name, qty, tag) VALUES ('outer_after', 30, 'kept');
COMMIT;
});

$node_pub->wait_for_catchup('sub_fail');

is( $node_sub->safe_psql(
		'postgres', "SELECT name, qty, tag FROM app.items ORDER BY id"),
	qq(existing_before_reg|5|valid
outer_before|10|valid
outer_after|30|kept),
	'ROLLBACK and SAVEPOINT subtransaction rollback discarded aborted DDL/DML while replicating committed DDL/DML'
);

is( $node_sub->safe_psql(
		'postgres',
		"SELECT count(*) FROM pg_attribute WHERE attrelid = 'app.items'::regclass AND attname IN ('ghost_col', 'subxact_aborted_col')"
	),
	'0',
	'aborted transaction and subtransaction columns never created on subscriber'
);

# -------------------------------------------------------------------------
# 4. Fail-closed rejection of unsupported / bypass DDLs on registered tables
# -------------------------------------------------------------------------
expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items SET SCHEMA other",
	qr/unsupported DDL modification|SET SCHEMA is not supported/,
	'MIX-14.set-schema rejects ALTER TABLE SET SCHEMA');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items ALTER COLUMN qty TYPE int USING qty + 100",
	qr/ALTER COLUMN \.\.\. TYPE \.\.\. USING is not supported/,
	'reject same-type heap-rewriting ALTER COLUMN TYPE ... USING');

expect_psql_error(
	$node_pub,
	"CREATE INDEX CONCURRENTLY idx_items_conc ON app.items (name)",
	qr/CREATE INDEX CONCURRENTLY is not supported on pg_ddlsync tables/,
	'MIX-14.concurrent-index-create rejects CREATE INDEX CONCURRENTLY on registered table');

$node_pub->safe_psql('postgres',
	"CREATE INDEX idx_items_name ON app.items (name)");
$node_pub->wait_for_catchup('sub_fail');

expect_psql_error(
	$node_pub,
	"DROP INDEX CONCURRENTLY app.idx_items_name",
	qr/DROP INDEX CONCURRENTLY is not supported on pg_ddlsync tables/,
	'MIX-14.concurrent-index-drop rejects DROP INDEX CONCURRENTLY on registered table');

expect_psql_error(
	$node_pub,
	"DROP INDEX app.idx_items_name CASCADE",
	qr/unsupported DDL modification/,
	'reject DROP INDEX CASCADE on registered table');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items ADD COLUMN bad_ser serial",
	qr/adding serial or IDENTITY column .* via ALTER TABLE is not supported/,
	'MIX-14.add-serial rejects adding serial column via ALTER TABLE');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items ADD COLUMN bad_ident int GENERATED ALWAYS AS IDENTITY",
	qr/adding serial or IDENTITY column .* via ALTER TABLE is not supported/,
	'reject adding IDENTITY column via ALTER TABLE');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items DROP COLUMN tag CASCADE",
	qr/unsupported DDL modification/,
	'reject ALTER TABLE DROP COLUMN CASCADE');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items ADD COLUMN ref_id int REFERENCES app.bad_parent(id)",
	qr/unsupported DDL modification/,
	'MIX-14.foreign-key rejects inline ADD COLUMN ... REFERENCES foreign key');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items SET UNLOGGED",
	qr/unsupported DDL modification/,
	'MIX-14.set-unlogged rejects ALTER TABLE SET UNLOGGED on registered table');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items ADD CONSTRAINT distinct_qty EXCLUDE USING btree (qty WITH =)",
	qr/unsupported DDL modification/,
	'MIX-14.exclusion rejects an exclusion constraint');

expect_psql_error(
	$node_pub,
	"ALTER TABLE app.items ADD CONSTRAINT unique_qty UNIQUE (qty) DEFERRABLE",
	qr/unsupported DDL modification/,
	'MIX-14.deferrable rejects a deferred unique constraint');

# Verify Set A operational commands (trigger, RLS, OWNER TO) succeed on publisher,
# while Set C DROP OWNED BY on a role owning a registered table is blocked!
$node_pub->safe_psql(
	'postgres', q{
CREATE ROLE tbl_owner_tmp SUPERUSER;
CREATE FUNCTION app.noop_trig() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER tr_items BEFORE INSERT ON app.items FOR EACH ROW EXECUTE FUNCTION app.noop_trig();
ALTER TABLE app.items ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.items OWNER TO tbl_owner_tmp;
});

expect_psql_error(
	$node_pub,
	"DROP OWNED BY tbl_owner_tmp",
	qr/unsupported DDL modification on pg_ddlsync registered table "app\.items"/,
	'reject DROP OWNED BY when role owns a registered table');

$node_pub->safe_psql(
	'postgres', q{
ALTER TABLE app.items OWNER TO CURRENT_USER;
DROP TRIGGER tr_items ON app.items;
DROP ROLE tbl_owner_tmp;
});

expect_psql_error(
	$node_pub,
	"DROP TABLE app.items CASCADE",
	qr/unsupported DDL modification/,
	'MIX-14.cascade-drop rejects DROP TABLE CASCADE on registered table');

expect_psql_error(
	$node_pub,
	"DROP SCHEMA app CASCADE",
	qr/unsupported DDL modification/,
	'reject DROP SCHEMA CASCADE affecting registered table');

$node_pub->safe_psql('postgres', "COMMENT ON INDEX app.idx_items_name IS 'intact'");
$node_pub->wait_for_catchup('sub_fail');
for my $node ($node_pub, $node_sub)
{
	is($node->safe_psql('postgres', q{
SELECT obj_description('app.idx_items_name'::regclass, 'pg_class'),
       relpersistence, (SELECT count(*) FROM app.items)
FROM pg_class WHERE oid = 'app.items'::regclass}), 'intact|p|3',
		'after rejected changes the published table, index and rows are intact');
}

expect_psql_error(
	$node_pub,
	"ALTER PUBLICATION p_ddl RENAME TO p_ddl_moved",
	qr/cannot rename publication "p_ddl"/,
	'reject renaming internal publication p_ddl');

expect_psql_error(
	$node_pub,
	"DROP PUBLICATION p_ddl",
	qr/cannot drop publication "p_ddl"/,
	'reject dropping internal publication p_ddl');

expect_psql_error(
	$node_pub,
	"CREATE PUBLICATION p_all_bad FOR TABLE ddlsync.managed_tables",
	qr/ddlsync\.managed_tables must not be published/,
	'reject explicit publication of ddlsync.managed_tables');

expect_psql_error(
	$node_pub,
	"TRUNCATE ddlsync.ddl_channel",
	qr/cannot truncate pg_ddlsync internal tables/,
	'reject TRUNCATE on ddl_channel');

expect_psql_error(
	$node_pub,
	"INSERT INTO ddlsync.ddl_channel VALUES (1, 'x', gen_random_uuid(), 'register_table', 'app', 'x', '{p_biz}', '', now())",
	qr/accepts only incremental logical replication inserts/,
	'reject direct SQL INSERT into ddl_channel');

# -------------------------------------------------------------------------
# 5. Subscriber-side local modification guards
# -------------------------------------------------------------------------
expect_psql_error(
	$node_sub,
	"ALTER SUBSCRIPTION sub_fail DROP PUBLICATION p_ddl",
	qr/cannot detach p_ddl from subscription "sub_fail" while tables are registered/,
	'reject detaching p_ddl while managed_tables is non-empty on subscriber');

expect_psql_error(
	$node_sub,
	"ALTER TABLE app.items ADD COLUMN rogue_local int",
	qr/cannot locally modify replicated pg_ddlsync table "app\.items" on subscriber.*synchronization failures and prevent logical replication from advancing.*set pg_ddlsync\.allow_subscriber_ddl = on/s,
	'reject local ALTER TABLE on subscriber with replication stall warning and allow_subscriber_ddl hint');

expect_psql_error(
	$node_sub,
	"CREATE INDEX CONCURRENTLY idx_sub_rogue ON app.items (qty)",
	qr/cannot locally modify replicated pg_ddlsync table "app\.items" on subscriber.*set pg_ddlsync\.allow_subscriber_ddl = on/s,
	'reject local CREATE INDEX CONCURRENTLY on subscriber with allow_subscriber_ddl hint');

# Verify explicit override via pg_ddlsync.allow_subscriber_ddl = on works on subscriber
# while still protecting internal ddlsync tables, and blocks again once reset!
$node_sub->safe_psql(
	'postgres', q{
SET pg_ddlsync.allow_subscriber_ddl = on;
CREATE INDEX CONCURRENTLY idx_sub_forced_qty ON app.items (qty);
COMMENT ON TABLE app.items IS 'forced subscriber comment';
DROP INDEX CONCURRENTLY app.idx_sub_forced_qty;
});

expect_psql_error(
	$node_sub,
	"SET pg_ddlsync.allow_subscriber_ddl = on; DROP TABLE ddlsync.ddl_channel;",
	qr/cannot alter or drop pg_ddlsync internal tables/,
	'internal tables remain protected on subscriber even with allow_subscriber_ddl = on');

expect_psql_error(
	$node_sub,
	"COMMENT ON TABLE app.items IS NULL",
	qr/cannot locally modify replicated pg_ddlsync table "app\.items" on subscriber/,
	'subscriber guard immediately active again in default session');

# -------------------------------------------------------------------------
# 6. Subscriber Apply Failure #1: Subscriber column mismatch & Zero-Loss Auto-Recovery
# -------------------------------------------------------------------------
my $log_offset = -s $node_sub->logfile;

# Create app.mismatch_orders with mismatched column on subscriber first
$node_pub->safe_psql(
	'postgres', q{
CREATE TABLE app.mismatch_orders (id int PRIMARY KEY, amount int NOT NULL);
ALTER PUBLICATION p_biz ADD TABLE app.mismatch_orders;
});
$node_sub->safe_psql(
	'postgres', q{
CREATE TABLE app.mismatch_orders (id int PRIMARY KEY, wrong_col text);
ALTER SUBSCRIPTION sub_fail REFRESH PUBLICATION WITH (copy_data = false);
});
$node_pub->wait_for_catchup('sub_fail');

# Publisher registers app.mismatch_orders, alters it, and inserts 3 rows
$node_pub->safe_psql('postgres',
	"SELECT ddlsync.register_table('app.mismatch_orders')");
$node_pub->safe_psql('postgres',
	"ALTER TABLE app.mismatch_orders ADD COLUMN note text DEFAULT 'ok'");
$node_pub->safe_psql(
	'postgres', q{
INSERT INTO app.mismatch_orders (id, amount, note) VALUES (1, 100, 'a'), (2, 200, 'b'), (3, 300, 'c');
});

# Subscriber apply worker fails on column layout mismatch
$log_offset = $node_sub->wait_for_log(
	qr/ERROR:  subscriber table "app\.mismatch_orders" column layout does not match publisher/,
	$log_offset);

$node_sub->poll_query_until('postgres',
	"SELECT apply_error_count > 0 FROM pg_stat_subscription_stats WHERE subname = 'sub_fail'"
);

# Fix the unmanaged subscriber table schema locally to match publisher's initial layout
$node_sub->safe_psql(
	'postgres', q{
ALTER TABLE app.mismatch_orders DROP COLUMN wrong_col, ADD COLUMN amount int NOT NULL DEFAULT 0;
});

# Apply worker automatically retries and replays register_table + ALTER TABLE + all 3 queued rows!
$node_pub->wait_for_catchup('sub_fail');

is( $node_sub->safe_psql(
		'postgres',
		"SELECT id, amount, note FROM app.mismatch_orders ORDER BY id"),
	qq(1|100|a
2|200|b
3|300|c),
	'subscriber auto-recovered after fixing column layout mismatch with zero data loss'
);

# -------------------------------------------------------------------------
# 6b. Subscriber Apply Failure #2: Pre-existing non-empty unsynced table
#     (SUBREL_STATE_UNKNOWN) rejected until cleared, then auto-recovers
# -------------------------------------------------------------------------
$log_offset = -s $node_sub->logfile;

$node_sub->safe_psql(
	'postgres', q{
CREATE TABLE app.unready_sub_tbl (id int PRIMARY KEY, v text);
INSERT INTO app.unready_sub_tbl VALUES (999, 'stale_local_row');
});
$node_pub->safe_psql(
	'postgres', q{
CREATE TABLE app.unready_sub_tbl (id int PRIMARY KEY, v text);
ALTER PUBLICATION p_biz ADD TABLE app.unready_sub_tbl;
SELECT ddlsync.register_table('app.unready_sub_tbl');
INSERT INTO app.unready_sub_tbl VALUES (1, 'clean_pub_row');
});

$log_offset = $node_sub->wait_for_log(
	qr/ERROR:  table "app\.unready_sub_tbl" is not in READY state on subscriber/,
	$log_offset);

# Clear the stale unsynced row on subscriber -> Apply Worker auto-attaches & catches up!
$node_sub->safe_psql('postgres', "TRUNCATE app.unready_sub_tbl");
$node_pub->wait_for_catchup('sub_fail');

is( $node_sub->safe_psql('postgres', "SELECT id, v FROM app.unready_sub_tbl"),
	'1|clean_pub_row',
	'non-empty unsynced subscriber table rejected and auto-recovered once cleared'
);

# -------------------------------------------------------------------------
# 6c. A missing type must hold back the entire transaction and later
# payments, whether the subscriber retries automatically or disables itself.
# -------------------------------------------------------------------------
$node_pub->safe_psql('postgres', q{
CREATE TABLE app.payments(id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE app.payments;
SELECT ddlsync.register_table('app.payments')});
$node_pub->wait_for_catchup('sub_fail');

for my $case (['auto-retry', 'grade', 1], ['disabled-on-error', 'quality', 2])
{
	my ($mode, $column, $id) = @$case;
	my $type = "CREATE TYPE app.item_$column AS ENUM ('A', 'B')";
	my $label = "REC-01.$mode";
	my $re_enable = $mode eq 'disabled-on-error';
	$node_sub->safe_psql('postgres',
		'ALTER SUBSCRIPTION sub_fail SET (disable_on_error = true)') if $re_enable;
	$log_offset = -s $node_sub->logfile;
	$node_pub->safe_psql('postgres', qq{
$type;
BEGIN;
ALTER TABLE app.items ADD COLUMN $column app.item_$column NOT NULL DEFAULT 'A';
INSERT INTO app.items (name, qty, tag, $column) VALUES ('stall_$id', 60, 'queued', 'B');
UPDATE app.items SET $column = 'B', qty = 61 WHERE name = 'outer_after';
COMMIT;
INSERT INTO app.payments VALUES ($id)});
	$node_sub->wait_for_log(qr/ERROR:  type "app\.item_$column" does not exist/, $log_offset);
	if ($re_enable)
	{
		$node_sub->poll_query_until('postgres',
			"SELECT NOT subenabled FROM pg_subscription WHERE subname = 'sub_fail'")
		  or die 'subscription was not disabled after a missing type';
	}
	is($node_sub->safe_psql('postgres', "SELECT subenabled FROM pg_subscription WHERE subname='sub_fail'"),
		$re_enable ? 'f' : 't', "$label\@enabled retry policy determines worker state");
	is($node_sub->safe_psql('postgres', qq{
SELECT count(*) FROM pg_attribute WHERE attrelid='app.items'::regclass AND attname='$column';
SELECT count(*) FROM app.items WHERE name='stall_$id';
SELECT count(*) FROM app.payments WHERE id=$id}),
		"0\n0\n0", "$label\@blocked no partial change or later payment");

	$node_sub->safe_psql('postgres', $type);
	$node_sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sub_fail ENABLE') if $re_enable;
	$node_pub->wait_for_catchup('sub_fail');
	is($node_sub->safe_psql('postgres', qq{
SELECT name, qty, $column FROM app.items WHERE name IN ('outer_after','stall_$id') ORDER BY id;
SELECT count(*) FROM app.payments WHERE id=$id}),
		"outer_after|61|B\nstall_$id|60|B\n1", "$label\@retry repair replays the full backlog once");
}

# -------------------------------------------------------------------------
# 7. Subscriber Apply Failure #4: disable_on_error + ALTER SUBSCRIPTION ... SKIP
# -------------------------------------------------------------------------
$log_offset = -s $node_sub->logfile;

# Publisher creates, populates (non-empty!), publishes & registers app.missing_on_sub
# without subscriber having synced it -> rejected to prevent silent loss of pre-existing rows!
$node_pub->safe_psql(
	'postgres', q{
CREATE TABLE app.missing_on_sub (id int PRIMARY KEY);
INSERT INTO app.missing_on_sub VALUES (1);
ALTER PUBLICATION p_biz ADD TABLE app.missing_on_sub;
});
$node_pub->safe_psql('postgres',
	"SELECT ddlsync.register_table('app.missing_on_sub')");
$node_pub->safe_psql('postgres',
	"SELECT ddlsync.unregister_table('app.missing_on_sub')");

# Wait for disable_on_error to automatically disable sub_fail
$node_sub->poll_query_until('postgres',
	"SELECT subenabled = false FROM pg_subscription WHERE subname = 'sub_fail'"
);

my $log_contents = slurp_file($node_sub->logfile, $log_offset);
ok( $log_contents =~
	  qr/ERROR:  registered table "app\.missing_on_sub" does not exist on subscriber.*\n(?:.*\n)*?.*CONTEXT:.*finished at ([[:xdigit:]]+\/[[:xdigit:]]+)/m,
	'extracted failed transaction finish LSN from subscriber log');
my $skip_lsn = $1;

# Skip the failed register_table transaction and re-enable subscription
$node_sub->safe_psql('postgres',
	"ALTER SUBSCRIPTION sub_fail SKIP (lsn = '$skip_lsn')");
$node_sub->safe_psql('postgres', "ALTER SUBSCRIPTION sub_fail ENABLE");

# Subsequent business traffic on healthy tables continues cleanly
$node_pub->safe_psql('postgres',
	"INSERT INTO app.items (name, qty, tag) VALUES ('after_skip', 50, 'resumed')");
$node_pub->wait_for_catchup('sub_fail');

is( $node_sub->safe_psql(
		'postgres', "SELECT qty, tag FROM app.items WHERE name = 'after_skip'"
	),
	'50|resumed',
	'disable_on_error + ALTER SUBSCRIPTION SKIP LSN resumed pipeline cleanly');

# -------------------------------------------------------------------------
# 8. Origin loop guard & malformed NULL array element rejection
# -------------------------------------------------------------------------
my $sub_node_id =
  $node_sub->safe_psql('postgres', "SELECT ddlsync.local_node_id()");

# Replace publisher extension channel with raw heap table to inject forged payloads
$node_pub->safe_psql(
	'postgres', q{
BEGIN;
CREATE TEMP TABLE chan_copy (LIKE ddlsync.ddl_channel);
DROP EXTENSION pg_ddlsync CASCADE;
CREATE SCHEMA IF NOT EXISTS ddlsync;
CREATE TABLE ddlsync.ddl_channel (LIKE chan_copy) USING heap;
ALTER PUBLICATION p_ddl SET TABLE ddlsync.ddl_channel;
COMMIT;
});

$log_offset = -s $node_sub->logfile;
$node_pub->safe_psql(
	'postgres', qq{
INSERT INTO ddlsync.ddl_channel VALUES
    (2, '$sub_node_id', gen_random_uuid(),
     'register_table', 'app', 'items', ARRAY['p_biz'],
     '', clock_timestamp());
});

$node_sub->poll_query_until('postgres',
	"SELECT subenabled = false FROM pg_subscription WHERE subname = 'sub_fail'"
);
$log_contents = slurp_file($node_sub->logfile, $log_offset);
like(
	$log_contents,
	qr/pg_ddlsync event returned to its origin node "\Q$sub_node_id\E"/,
	'origin loop guard rejected forged event carrying subscriber node_id');
$log_contents =~ qr/finished at ([[:xdigit:]]+\/[[:xdigit:]]+)/m
  or die "missing finish LSN for loop test";
$skip_lsn = $1;

$node_sub->safe_psql('postgres',
	"ALTER SUBSCRIPTION sub_fail SKIP (lsn = '$skip_lsn')");
$node_sub->safe_psql('postgres', "ALTER SUBSCRIPTION sub_fail ENABLE");

# Inject NULL element inside pub_names array
$log_offset = -s $node_sub->logfile;
$node_pub->safe_psql(
	'postgres', q{
INSERT INTO ddlsync.ddl_channel VALUES
    (2, 'forged-origin', gen_random_uuid(),
     'register_table', 'app', 'items', ARRAY['p_biz', NULL],
     '', clock_timestamp());
});

$node_sub->poll_query_until('postgres',
	"SELECT subenabled = false FROM pg_subscription WHERE subname = 'sub_fail'"
);
$log_contents = slurp_file($node_sub->logfile, $log_offset);
like(
	$log_contents,
	qr/pg_ddlsync event field "pub_names" must not contain null elements/,
	'malformed NULL element in pub_names rejected cleanly');

$node_sub->stop;
$node_pub->stop;

done_testing();
