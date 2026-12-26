# Copyright (c) 2026, PostgreSQL Global Development Group

# Promote the middle node of a cascade with work queued on the downstream hop.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $relay = node('relay', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $standby = PostgreSQL::Test::Cluster->new('standby');
my $sub = node('sub');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }
sub replica { return $standby->safe_psql('postgres', shift); }

# Synchronize the downstream failover slot before starting upstream writes.
$relay->backup('base');
$standby->init_from_backup($relay, 'base', has_streaming => 1);
my $conn = $relay->connstr . ' dbname=postgres';
$standby->append_conf('postgresql.conf', qq{
hot_standby_feedback = on
sync_replication_slots = on
primary_slot_name = 'physical'
primary_conninfo = '$conn'
});
$relay->safe_psql('postgres', "SELECT pg_create_physical_replication_slot('physical')");
$standby->start;
$relay->append_conf('postgresql.conf', q{
synchronized_standby_slots = 'physical'
autovacuum = off
});
$relay->reload;
$relay->poll_query_until('postgres',
	"SELECT current_setting('synchronized_standby_slots') = 'physical'")
  or die 'physical slot not configured';
subscribe($relay, $sub, 'bc', undef, 'WITH (failover = true, disable_on_error = true)');
my $slot = q{SELECT confirmed_flush_lsn FROM pg_replication_slots
WHERE slot_name = 'bc' AND failover AND synced AND NOT temporary AND invalidation_reason IS NULL};
$standby->poll_query_until('postgres', "SELECT EXISTS ($slot)")
  or die 'downstream slot never became persistent';

subscribe($pub, $relay, 'ab', undef, 'WITH (disable_on_error = true)');
publish(q{
CREATE TABLE orders (id int PRIMARY KEY, qty int);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1, 10);
INSERT INTO payments VALUES (1)});
$pub->wait_for_catchup('ab');
$relay->wait_for_catchup('bc');
target('ALTER SUBSCRIPTION bc DISABLE');
$relay->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'bc'")
  or die 'downstream still connected';
my $position = $relay->safe_psql('postgres',
	"SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name = 'bc'");
$standby->poll_query_until('postgres', $slot, $position)
  or die 'downstream slot position never synchronized';

# This transaction reaches both copies of the relay, but not the last hop.
publish(q{
BEGIN;
ALTER TABLE orders ADD COLUMN price int DEFAULT 5;
UPDATE orders SET qty = qty + 1 WHERE id = 1;
INSERT INTO payments VALUES (2);
COMMIT});
$pub->wait_for_catchup('ab');
$relay->wait_for_replay_catchup($standby);
my $origin = q{SELECT remote_lsn FROM pg_replication_origin_status o
JOIN pg_subscription s ON o.external_id = 'pg_' || s.oid::text WHERE s.subname = 'ab'};
my $applied = $relay->safe_psql('postgres', $origin);
isnt($applied, '', 'upstream position recorded');
is(replica('TABLE orders'), '1|11|5', 'standby replayed pending migration');
is(target('TABLE orders'), '1|10', 'last hop still has original data');
$relay->stop('immediate');
$standby->promote;
is(replica($slot), $position, 'promoted relay retained downstream slot');
is(replica($origin), $applied, 'promoted relay retained upstream progress');

# Resume from the original slot. Do not create a new slot or copy any tables.
my $new_conn = $standby->connstr . ' dbname=postgres';
target("ALTER SUBSCRIPTION bc CONNECTION '$new_conn'");
target('ALTER SUBSCRIPTION bc ENABLE');
check_payment($sub, 'bc', 2);
is(target('TABLE orders'), '1|11|5', 'REC-14.cascade replayed pending changes once');
publish(q{
BEGIN;
ALTER TABLE orders RENAME COLUMN price TO amount;
INSERT INTO orders (id, qty) VALUES (2, 20);
INSERT INTO payments VALUES (3);
COMMIT});
check_payment($standby, 'ab', 3);
check_payment($sub, 'bc', 3);
my $rows = 'SELECT id, qty, amount FROM orders ORDER BY id; TABLE payments ORDER BY id';
is(target($rows), "1|11|5\n2|20|5\n1\n2\n3", 'REC-14.cascade fresh DDL and DML reached last hop');
is(replica($rows), publish($rows), 'new relay and original publisher agree');
is(target($rows), publish($rows), 'all three nodes agree after promotion');

$sub->stop;
$standby->stop;
$pub->stop;
done_testing();
