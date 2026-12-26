# Copyright (c) 2026, PostgreSQL Global Development Group

# Promote a physical standby with a real, synchronized logical slot.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $standby = PostgreSQL::Test::Cluster->new('standby');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }
sub replica { return $standby->safe_psql('postgres', shift); }

$pub->backup('base');
$standby->init_from_backup($pub, 'base', has_streaming => 1);
my $conn = $pub->connstr . ' dbname=postgres';
$standby->append_conf('postgresql.conf', qq{
hot_standby_feedback = on
sync_replication_slots = off
primary_slot_name = 'physical'
primary_conninfo = '$conn'
});
publish("SELECT pg_create_physical_replication_slot('physical')");
$standby->start;
# Keep the standby ahead of the logical subscriber. Suppress unrelated
# transaction IDs while synchronizing the first slot snapshot.
$pub->append_conf('postgresql.conf', q{
synchronized_standby_slots = 'physical'
autovacuum = off
});
$pub->reload;
$pub->poll_query_until('postgres',
	"SELECT current_setting('synchronized_standby_slots') = 'physical'")
  or die 'physical slot not configured';
subscribe($pub, $sub, 'sales', undef, 'WITH (failover = true, disable_on_error = true)');
my $identity = publish('SELECT ddlsync.local_node_id()');
my $confirmed = q{SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name = 'sales'};
my $flush = 'SELECT pg_current_wal_flush_lsn()';
sub preflight
{
	my ($lsn, $slot_lsn, $node) = @_;
	return replica(qq{\\set node_id '$node'
\\set slot sales
\\set target_lsn '$lsn'
\\set slot_lsn '$slot_lsn'
\\i tools/promotion.sql});
}
$pub->wait_for_replay_catchup($standby);
like(preflight(publish($flush), publish($confirmed), $identity), qr/^missing slot\|/,
	'REC-15.unsynced physical replay alone cannot replace a missing slot');
$standby->append_conf('postgresql.conf', 'sync_replication_slots = on');
$standby->reload;
my $slot = q{SELECT confirmed_flush_lsn FROM pg_replication_slots
WHERE slot_name = 'sales' AND failover AND synced AND NOT temporary AND invalidation_reason IS NULL};
$standby->poll_query_until('postgres', "SELECT EXISTS ($slot)")
  or die 'failover slot never became persistent';

publish(q{
CREATE TABLE orders (id int PRIMARY KEY, qty int);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1, 4);
INSERT INTO payments VALUES (1)});
$pub->wait_for_catchup('sales');
target('ALTER SUBSCRIPTION sales DISABLE');
$pub->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'")
  or die 'logical slot still active';
my $position = publish($confirmed);
$standby->poll_query_until('postgres', $slot, $position)
  or die 'failover slot did not reach the acknowledged position';

like(preflight(publish($flush), $position, 'different'), qr/^different publisher\|/,
	'preflight checks the publisher identity');
like(preflight(publish($flush), '0/1', $identity), qr/^slot position mismatch\|/,
	'REC-15.position a slot name alone is insufficient');

replica('SELECT pg_wal_replay_pause()');
$standby->poll_query_until('postgres', "SELECT pg_get_wal_replay_pause_state() = 'paused'")
  or die 'standby replay did not pause';
# Only the standby can receive this migration before promotion.
publish(q{
SET synchronous_commit = on;
BEGIN;
ALTER TABLE orders ADD COLUMN price int DEFAULT 10;
UPDATE orders SET qty = qty + 1 WHERE id = 1;
INSERT INTO orders VALUES (2, 6, 20);
COMMIT;
INSERT INTO payments VALUES (2)});
my $target = publish($flush);
like(preflight($target, $position, $identity), qr/^replay behind\|/,
	'REC-15.lag the slot is current but the migration has not replayed');
replica('SELECT pg_wal_replay_resume()');
$pub->wait_for_replay_catchup($standby);
like(preflight($target, $position, $identity), qr/^positions match\|/,
	'REC-15.ready the confirmed position and committed WAL are present');
my $rows = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
is(target($rows), "1|4\n1", 'subscriber is still missing both transactions');
is(replica($rows), "1|5|10\n2|6|20\n1\n2", 'standby replayed the full backlog');
$pub->stop('immediate');
$standby->promote;
is(replica($slot), $position, 'REC-11.failover promotion preserved the unconsumed slot');
is(replica('SELECT ddlsync.local_node_id()'), $identity, 'publisher identity survived');
my $registry = 'SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1';
is(replica($registry), "orders\npayments", 'promoted publisher retained both registrations');

# Reconnect the existing subscription without creating a slot or copying rows.
my $new_conn = $standby->connstr . ' dbname=postgres';
target("ALTER SUBSCRIPTION sales CONNECTION '$new_conn'");
target('ALTER SUBSCRIPTION sales ENABLE');
check_payment($sub, 'sales', 2);
is(target($rows), "1|5|10\n2|6|20\n1\n2", 'REC-11.failover pending migration and writes arrived once');
$standby->wait_for_catchup('sales');
is(replica("SELECT ddlsync.check_downstream('orders')"), 't', 'new writer sees a ready stream');
replica(q{
ALTER TABLE orders RENAME COLUMN price TO amount;
INSERT INTO orders (id, qty) VALUES (3, 7);
INSERT INTO payments VALUES (3)});
check_payment($sub, 'sales', 3);
is(target('SELECT id, qty, amount FROM orders ORDER BY id'), "1|5|10\n2|6|20\n3|7|10",
	'REC-11.failover fresh DDL and writes use the migrated definition');
is(target(q{SELECT column_default FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'orders' AND column_name = 'amount'}),
	'10', 'the renamed column retains its default on the subscriber');
is(target($registry), "orders\npayments", 'target retained both registrations');
is(target($rows), replica($rows), 'all orders and payments agree after promotion');
is(target(q{SELECT apply_error_count, sync_table_error_count, confl_update_missing
FROM pg_stat_subscription_stats WHERE subname = 'sales'}), '0|0|0', 'no replay errors or missing updates');

$sub->stop;
$standby->stop;
done_testing();
