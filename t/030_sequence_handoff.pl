# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sub_demo');

sub sync_sequences
{
	my ($action, $count) = @_;
	$sub->safe_psql('postgres', "ALTER SUBSCRIPTION sub_demo $action");
	$sub->poll_query_until('postgres', qq{
SELECT count(*) = $count AND bool_and(r.srsubstate = 'r')
FROM pg_subscription_rel r JOIN pg_subscription s ON s.oid = r.srsubid
JOIN pg_class c ON c.oid = r.srrelid
WHERE s.subname = 'sub_demo' AND c.relkind = 'S'})
	  or die "waiting for $count ready sequences after $action";
	$pub->wait_for_catchup('sub_demo');
}

$pub->safe_psql('postgres', q{
CREATE TABLE orders (id serial PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders DEFAULT VALUES;
CREATE PUBLICATION p_seq FOR ALL SEQUENCES;
});
$pub->wait_for_catchup('sub_demo');
my $serial = 'SELECT last_value, is_called FROM orders_id_seq';
is($sub->safe_psql('postgres', $serial), '1|f', 'REC-07.serial@initial row replay leaves serial uncalled');
sync_sequences('ADD PUBLICATION p_seq', 1);
is($sub->safe_psql('postgres', $serial), '1|t', 'REC-07.serial@sync initial sync copies the called flag');

$pub->safe_psql('postgres', q{
CREATE TABLE tickets (id bigint GENERATED ALWAYS AS IDENTITY
    (START WITH 10 INCREMENT BY 5) PRIMARY KEY);
SELECT ddlsync.register_table('tickets');
INSERT INTO tickets DEFAULT VALUES;
INSERT INTO orders DEFAULT VALUES;
});
$pub->wait_for_catchup('sub_demo');
my $counters = "$serial; SELECT last_value, is_called FROM tickets_id_seq";
is($sub->safe_psql('postgres', $counters), "1|t\n10|f",
	'REC-07.identity-step-five@initial new rows leave both subscriber counters behind');
sync_sequences('REFRESH PUBLICATION', 2);
is($sub->safe_psql('postgres', $counters), "1|t\n10|t",
	'REC-07.identity-step-five@sync publication refresh discovers only the new identity sequence');

# Stop source writes after this transaction and let the final rows arrive.
$pub->safe_psql('postgres', q{
BEGIN;
INSERT INTO orders DEFAULT VALUES;
INSERT INTO tickets DEFAULT VALUES;
COMMIT;
});
$pub->wait_for_catchup('sub_demo');
my $rows = 'SELECT id FROM orders ORDER BY id; SELECT id FROM tickets ORDER BY id';
is($sub->safe_psql('postgres', $rows), "1\n2\n3\n10\n15",
	'REC-07.identity-step-five@rows both tables caught up before switchover');
sync_sequences('REFRESH SEQUENCES', 2);
is($sub->safe_psql('postgres', $counters), $pub->safe_psql('postgres', $counters),
	'REC-07.serial@counters final refresh copies both stopped counters');

sub pause_subscription
{
	my ($subscriber) = @_;
	$subscriber->safe_psql('postgres', 'ALTER SUBSCRIPTION sub_demo DISABLE');
	$subscriber->poll_query_until('postgres', q{
SELECT NOT EXISTS (SELECT FROM pg_stat_subscription
                   WHERE subname = 'sub_demo' AND pid IS NOT NULL)})
	  or die 'waiting for subscription workers to stop';
}

pause_subscription($sub);
$pub->stop;
is($sub->safe_psql('postgres', 'INSERT INTO orders DEFAULT VALUES RETURNING id'), '4',
	'REC-07.serial@key the new writer follows keys 1 through 3');
is($sub->safe_psql('postgres', 'INSERT INTO tickets DEFAULT VALUES RETURNING id'), '20',
	'REC-07.identity-step-five@key the new writer follows keys 10 and 15');

# Disabling apply is reversible and leaves the subscriber guard in force.
my $migration = 'ALTER TABLE orders ADD COLUMN qty int DEFAULT 4';
my ($rc, undef, $err) = $sub->psql('postgres', $migration);
isnt($rc, 0, 'REC-09.paused@rejected a disabled subscription still guards local DDL');
like($err, qr/cannot locally modify replicated .*orders.* on subscriber/,
	'REC-09.paused@diagnostic the guard identifies the managed table');

# Retire the incoming stream permanently while its publisher is offline.
my $slot = $sub->safe_psql('postgres', q{
SELECT subslotname FROM pg_subscription WHERE subname = 'sub_demo'});
is($slot, 'sub_demo', 'record the slot for cleanup on the former writer');
my $inventory = 'SELECT relid, registered_at FROM ddlsync.managed_tables ORDER BY relid::text';
my $before = $sub->safe_psql('postgres', $inventory);
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sub_demo SET (slot_name = NONE)');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sub_demo');
is($sub->safe_psql('postgres', 'SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1'),
	"orders\ntickets", 'REC-09.retired@registry both tables remain registered');
is($sub->safe_psql('postgres', $inventory), $before, 'REC-09.retired@timestamps registration timestamps are unchanged');
$sub->safe_psql('postgres', $migration);
is($sub->safe_psql('postgres', q{
INSERT INTO orders(qty) VALUES (9);
SELECT * FROM orders ORDER BY id}), "1|4\n2|4\n3|4\n4|4\n5|9",
	'REC-09.retired@rows the first migration backfills prior orders and accepts the next key');
$sub->stop;

# Bring the former writer up in isolation only to release the retired slot.
$pub->start;
my $slot_state = "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'";
is($pub->safe_psql('postgres', $slot_state), 'f', 'REC-09.retired@inactive the old slot remains inactive');
$pub->safe_psql('postgres', "SELECT pg_drop_replication_slot('$slot')");
is($pub->safe_psql('postgres', $slot_state), '', 'REC-09.retired@cleanup the retired slot no longer retains WAL');
$pub->stop;

# Unplanned loss of a different publisher. An external ledger records a
# committed order and subsequent reservations during a subscription outage.
my $writer = node('writer', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $target = node('target');
subscribe($writer, $target, 'sub_demo');
$writer->safe_psql('postgres', q{
CREATE TABLE orders(id serial PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders DEFAULT VALUES});
$writer->wait_for_catchup('sub_demo');
pause_subscription($target);
my $missing = $writer->safe_psql('postgres', 'INSERT INTO orders DEFAULT VALUES RETURNING id');
my $reserved = $writer->safe_psql('postgres', q{
SELECT max(nextval('orders_id_seq')) FROM generate_series(1, 5)});
$writer->stop('immediate');

# Keep application writes paused. Neither the replicated data nor the table
# maximum after reconciling missing rows accounts for reserved IDs.
is($target->safe_psql('postgres', 'SELECT max(id) + 1 FROM orders'), $missing,
	'REC-08.base@key the apparent next key was already assigned on the lost publisher');
$target->safe_psql('postgres', "INSERT INTO orders VALUES ($missing)");
cmp_ok($target->safe_psql('postgres', 'SELECT max(id) + 1 FROM orders'), '<=', $reserved,
	'REC-08.base@reservation even the reconciled maximum would reuse a reservation');
$target->safe_psql('postgres', "SELECT setval('orders_id_seq', $reserved)");
is($target->safe_psql('postgres', q{
INSERT INTO orders DEFAULT VALUES;
SELECT id FROM orders ORDER BY id}), "1\n2\n8",
	'REC-08.base@recovery after manual recovery the first new order is above the recorded reservations');
$target->stop;
done_testing();
