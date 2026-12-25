# Copyright (c) 2026, PostgreSQL Global Development Group

# Walk the README setup on a new publisher, fixing prerequisites one by one.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = PostgreSQL::Test::Cluster->new('pub');
$pub->init(allows_streaming => 'logical');
$pub->start;
my $loaded = q{
SELECT count(*) FROM pg_get_loaded_modules() WHERE module_name = 'pg_ddlsync'};
is($pub->safe_psql('postgres', $loaded), '0', 'START-02.preload missing at startup');
$pub->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_ddlsync'
wal_level = replica
});
$pub->restart;
is($pub->safe_psql('postgres', $loaded), '1', 'restart loaded the extension');
is($pub->safe_psql('postgres', 'SHOW wal_level'), 'replica',
	'START-02.logical-wal publisher needs logical WAL');
$pub->append_conf('postgresql.conf', "wal_level = logical\ntrack_activities = off");
$pub->restart;
is($pub->safe_psql('postgres', 'SHOW wal_level'), 'logical', 'logical WAL enabled');
is($pub->safe_psql('postgres', 'SHOW track_activities'), 'off',
	'START-02.activity-tracking sender activity would be unavailable');
$pub->append_conf('postgresql.conf', 'track_activities = on');
$pub->reload;
$pub->poll_query_until('postgres', 'SHOW track_activities', 'on')
  or die 'could not enable activity tracking';
$pub->safe_psql('postgres', q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES});
my $sender = q{SELECT count(*) FROM pg_stat_replication
WHERE application_name = 'sub_demo' AND state = 'streaming'};
is($pub->safe_psql('postgres', $sender), '0', 'START-02.sender subscription not connected');
my $sub = node('sub');
subscribe($pub, $sub, 'sub_demo');
is($pub->safe_psql('postgres', $sender), '1', 'subscription is streaming');

# Only the administrator enrolls tables. The owner runs the migration.
$pub->safe_psql('postgres', q{
CREATE ROLE migration;
CREATE SCHEMA app AUTHORIZATION migration;
SET ROLE migration;
CREATE TABLE app.orders (id serial PRIMARY KEY, item text NOT NULL, amount int DEFAULT 0);
RESET ROLE;
SELECT ddlsync.register_table('app.orders');
SET ROLE migration;
BEGIN;
INSERT INTO app.orders (item, amount) VALUES ('keyboard', 100);
ALTER TABLE app.orders ADD COLUMN discount int NOT NULL DEFAULT 10;
INSERT INTO app.orders (item, amount, discount) VALUES ('monitor', 300, 50);
COMMIT;
CREATE INDEX idx_orders_item ON app.orders (item);
ALTER TABLE app.orders RENAME COLUMN amount TO price;
ALTER TABLE app.orders RENAME TO vip_orders});
$pub->wait_for_catchup('sub_demo');
is($sub->safe_psql('postgres', q{
SELECT relid::text, pg_get_serial_sequence('app.vip_orders', 'id')
FROM ddlsync.managed_tables}),
	'app.vip_orders|app.orders_id_seq',
	'JOIN-01.schema-missing bootstrap creates the schema, registration and owned sequence');
is($sub->safe_psql('postgres', 'SELECT * FROM app.vip_orders ORDER BY id'),
	"1|keyboard|100|10\n2|monitor|300|50",
	'START-01.base the quick start preserves both orders through both renames');
for my $peer ($pub, $sub)
{
	is($peer->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM pg_indexes
        WHERE schemaname = 'app' AND tablename = 'vip_orders'
          AND indexname = 'idx_orders_item' AND indexdef LIKE '%(item)'),
       (SELECT count(*) FROM pg_trigger
        WHERE tgrelid = 'app.vip_orders'::regclass AND NOT tgisinternal),
       (SELECT count(*) FROM pg_event_trigger)}),
		'1|0|0', 'item index exists without table or event triggers');
}

$pub->safe_psql('postgres', q{
CREATE TABLE app.payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('app.payments');
INSERT INTO app.payments VALUES (1)});
$pub->wait_for_catchup('sub_demo');
is($sub->safe_psql('postgres', 'SELECT * FROM app.payments'), '1',
	'JOIN-01.schema-exists the next table and payment reach the same schema');
$sub->stop;
$pub->stop;
done_testing();
