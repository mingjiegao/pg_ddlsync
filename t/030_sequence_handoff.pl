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
is($sub->safe_psql('postgres', $serial), '1|f', 'row replay leaves serial uncalled');
sync_sequences('ADD PUBLICATION p_seq', 1);
is($sub->safe_psql('postgres', $serial), '1|t', 'initial sync copies the called flag');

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
	'new rows leave both subscriber counters behind');
sync_sequences('REFRESH PUBLICATION', 2);
is($sub->safe_psql('postgres', $counters), "1|t\n10|t",
	'publication refresh discovers only the new identity sequence');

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
	'both tables caught up before switchover');
sync_sequences('REFRESH SEQUENCES', 2);
is($sub->safe_psql('postgres', $counters), $pub->safe_psql('postgres', $counters),
	'final refresh copies both stopped counters');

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
	'REC-07.serial the new writer follows keys 1 through 3');
is($sub->safe_psql('postgres', 'INSERT INTO tickets DEFAULT VALUES RETURNING id'), '20',
	'REC-07.identity-step-five the new writer follows keys 10 and 15');
$sub->stop;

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
	'REC-08.base the apparent next key was already assigned on the lost publisher');
$target->safe_psql('postgres', "INSERT INTO orders VALUES ($missing)");
cmp_ok($target->safe_psql('postgres', 'SELECT max(id) + 1 FROM orders'), '<=', $reserved,
	'even the reconciled maximum would reuse a reservation');
$target->safe_psql('postgres', "SELECT setval('orders_id_seq', $reserved)");
is($target->safe_psql('postgres', q{
INSERT INTO orders DEFAULT VALUES;
SELECT id FROM orders ORDER BY id}), "1\n2\n8",
	'after manual recovery the first new order is above the recorded reservations');
$target->stop;
done_testing();
