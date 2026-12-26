# Copyright (c) 2026, PostgreSQL Global Development Group

# Walk the README setup on a new publisher, fixing prerequisites one by one.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe wait_ready);
use Test::More;

my $pub = PostgreSQL::Test::Cluster->new('pub');
$pub->init(allows_streaming => 'logical');
$pub->start;
my $loaded = q{
SELECT count(*) FROM pg_get_loaded_modules() WHERE module_name = 'pg_ddlsync'};
is($pub->safe_psql('postgres', $loaded), '0', 'START-02.preload@before missing at startup');
$pub->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_ddlsync'
wal_level = replica
});
$pub->restart;
is($pub->safe_psql('postgres', $loaded), '1', 'START-02.preload@after restart loaded the extension');
is($pub->safe_psql('postgres', 'SHOW wal_level'), 'replica',
	'START-02.logical-wal@before publisher needs logical WAL');
$pub->append_conf('postgresql.conf', "wal_level = logical\ntrack_activities = off");
$pub->restart;
is($pub->safe_psql('postgres', 'SHOW wal_level'), 'logical', 'START-02.logical-wal@after logical WAL enabled');
is($pub->safe_psql('postgres', 'SHOW track_activities'), 'off',
	'START-02.activity-tracking@before sender activity would be unavailable');
$pub->append_conf('postgresql.conf', 'track_activities = on');
$pub->reload;
ok($pub->poll_query_until('postgres', 'SHOW track_activities', 'on'),
	'START-02.activity-tracking@after sender activity tracking enabled')
  or die 'could not enable activity tracking';
$pub->safe_psql('postgres', q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES});
my $sender = q{SELECT count(*) FROM pg_stat_replication
WHERE application_name = 'sub_demo' AND state = 'streaming'};
is($pub->safe_psql('postgres', $sender), '0', 'START-02.sender@before subscription not connected');
my $sub = node('sub');
subscribe($pub, $sub, 'sub_demo');
is($pub->safe_psql('postgres', $sender), '1', 'START-02.sender@after subscription is streaming');

# Use the subscriber-side check from the quick start. The renamed
# relation must exist before PostgreSQL plans the SELECT against it.
my $verify = q{
BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY;
SET LOCAL statement_timeout = '30s';
DO $$
BEGIN
    LOOP
        IF EXISTS (SELECT FROM ddlsync.managed_tables m
                   JOIN pg_class c ON c.oid = m.relid
                   JOIN pg_namespace n ON n.oid = c.relnamespace
                   WHERE n.nspname = 'app' AND c.relname = 'vip_orders') THEN
            EXIT WHEN (SELECT count(*) = 2 FROM app.vip_orders);
        END IF;
        PERFORM pg_sleep(0.2);
    END LOOP;
END $$;
SELECT * FROM app.vip_orders ORDER BY id;
COMMIT;};
my $early = $verify;
$early =~ s/30s/200ms/;
my ($timeout, undef, $reason) = $sub->psql('postgres', $early);
isnt($timeout, 0, 'START-01.base@timeout the verification wait is bounded');
like($reason, qr/statement timeout/, 'START-01.base@diagnostic a missing table waits without a premature SELECT');

# Start before the schema exists so the first lookup always misses.
my $reader = $sub->background_psql('postgres');
my $pid = $reader->query_safe('SELECT pg_backend_pid()');
$reader->query_until(qr/waiting/, "\\echo waiting\n$verify\n");
$sub->poll_query_until('postgres',
	"SELECT wait_event = 'PgSleep' FROM pg_stat_activity WHERE pid = $pid")
  or die 'quick start did not enter its wait loop';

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
is($reader->query_safe(''),
	"1|keyboard|100|10\n2|monitor|300|50",
	'START-01.base@rows the quick start preserves both orders through both renames');
$reader->quit;
is($sub->safe_psql('postgres', q{
SELECT relid::text, pg_get_serial_sequence('app.vip_orders', 'id')
FROM ddlsync.managed_tables}),
	'app.vip_orders|app.orders_id_seq',
	'JOIN-01.schema-missing@sequence bootstrap creates the schema, registration and owned sequence');
for my $peer ($pub, $sub)
{
	is($peer->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM pg_indexes
        WHERE schemaname = 'app' AND tablename = 'vip_orders'
          AND indexname = 'idx_orders_item' AND indexdef LIKE '%(item)'),
       (SELECT count(*) FROM pg_trigger
        WHERE tgrelid = 'app.vip_orders'::regclass AND NOT tgisinternal),
       (SELECT count(*) FROM pg_event_trigger)}),
		'1|0|0', 'START-01.base@index-' . $peer->name . ' item index exists without triggers');
}

$pub->safe_psql('postgres', q{
CREATE TABLE app.payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('app.payments');
INSERT INTO app.payments VALUES (1)});
$pub->wait_for_catchup('sub_demo');
is($sub->safe_psql('postgres', 'SELECT * FROM app.payments'), '1',
	'JOIN-01.schema-exists@rows the next table and payment reach the same schema');

# Reconnect to the same quiescent publisher to isolate the effect of
# retiring the old subscription. The dump/restore test changes publishers.
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sub_demo DISABLE');
my $inventory = q{
SELECT s.oid, s.subname, s.subslotname, s.subpublications,
       o.external_id, o.remote_lsn, o.local_lsn
FROM pg_subscription s
JOIN pg_replication_origin_status o ON o.external_id = 'pg_' || s.oid
WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND s.subname = 'sub_demo' AND NOT s.subenabled
  AND NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subid = s.oid AND pid IS NOT NULL)};
$sub->poll_query_until('postgres', "SELECT EXISTS ($inventory)")
  or die 'waiting for the old subscription to stop with its origin intact';
my $before = $sub->safe_psql('postgres', $inventory);
$pub->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sub_demo'")
  or die 'waiting for the old slot to become inactive';
my $conn = $pub->connstr . ' dbname=postgres';
my $replace = qq{
CREATE SUBSCRIPTION resumed CONNECTION '$conn'
    PUBLICATION p_ddl, p_biz WITH (copy_data = false)};
my ($rc, undef, $err) = $sub->psql('postgres', $replace);
isnt($rc, 0, 'START-06.disabled-channel@reject a disabled subscription still occupies the channel');
like($err, qr/only one incoming pg_ddlsync subscription/, 'START-06.disabled-channel@error the error identifies the conflict');
is($sub->safe_psql('postgres', $inventory), $before,
	'START-06.disabled-channel@unchanged the failed replacement preserves the old slot and origin inventory');
my $data = 'SELECT * FROM app.vip_orders ORDER BY id; SELECT * FROM app.payments';
is($sub->safe_psql('postgres', $data), $pub->safe_psql('postgres', $data),
	'START-06.disabled-channel@rows the two tables agree before skipping the second copy');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sub_demo');
$sub->safe_psql('postgres', $replace);
wait_ready($pub, $sub, 'resumed');
$pub->safe_psql('postgres', q{
ALTER TABLE app.payments ADD COLUMN qty int DEFAULT 3;
INSERT INTO app.payments VALUES (2, 4)});
$pub->wait_for_catchup('resumed');
is($sub->safe_psql('postgres', 'SELECT * FROM app.payments ORDER BY id'),
	"1|3\n2|4", 'START-06.disabled-channel@retry after retirement the same CREATE permits backfill and new rows');
$sub->stop;
$pub->stop;
done_testing();
