# Copyright (c) 2026, PostgreSQL Global Development Group

# Promote twice, each time after replaying DDL but before the transaction
# can commit. Rebuild a physical standby from the new subscriber each time.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', q{
CREATE PUBLICATION p_biz FOR ALL TABLES;
ALTER DATABASE postgres SET logical_decoding_work_mem = '64kB'});
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY, payload text);
CREATE TABLE payments (id int PRIMARY KEY, amount int);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (0, 'original');
INSERT INTO payments VALUES (0, 10)});
$pub->wait_for_catchup('sales');

for my $round (1, 2)
{
	my $standby = PostgreSQL::Test::Cluster->new("standby$round");
	$sub->backup('base');
	$standby->init_from_backup($sub, 'base', has_streaming => 1);
	$standby->start;
	$sub->wait_for_replay_catchup($standby);
	my $reader = $sub->background_psql('postgres');
	$reader->query_safe('BEGIN; SELECT * FROM payments WHERE id = 0 FOR UPDATE');
	my $pid = $reader->query_safe('SELECT pg_backend_pid()');
	my $start = ($round - 1) * 1000;
	my $end = $round * 1000;
	my $price = 10 * $round;
	$pub->safe_psql('postgres', qq{
SELECT pg_stat_reset_replication_slot('sales');
BEGIN;
ALTER TABLE orders ADD COLUMN price$round int DEFAULT $price;
INSERT INTO orders (id, payload, price$round)
    SELECT i, repeat('batch$round', 200), $price + 1 FROM generate_series($start+1, $end) i;
UPDATE payments SET amount = amount + 1 WHERE id = 0;
COMMIT;
INSERT INTO payments VALUES ($round, 20)});
	my $case = $round == 1 ? 'REC-14.inflight' : 'REC-14.repeat';
	ok($sub->poll_query_until('postgres', qq{
SELECT EXISTS (
    SELECT FROM pg_locks l JOIN pg_stat_subscription s USING (pid)
    WHERE s.subname = 'sales' AND l.relation = 'orders'::regclass
      AND l.mode = 'AccessExclusiveLock' AND l.granted
      AND $pid = ANY(pg_blocking_pids(l.pid)))}),
		"$case\@wait apply holds the DDL lock while waiting for the payment")
	  or die "round $round did not block between DDL and commit";

	# Flush even the partially replayed transaction to the standby.
	$sub->safe_psql('postgres', 'CHECKPOINT');
	$sub->wait_for_replay_catchup($standby);
	$sub->stop('immediate');
	eval { $reader->quit; };    # The crash closed this connection.
	$standby->promote;
	$sub = $standby;
	check_payment($sub, 'sales', $round, "$case\@progress later payment arrived once");
	ok($pub->poll_query_until('postgres', q{
SELECT spill_count > 1 AND spill_bytes > pg_size_bytes('1 MB')
FROM pg_stat_replication_slots WHERE slot_name = 'sales'}),
		"REC-14.spill\@round-$round round $round exceeded decoding memory");

	is($sub->safe_psql('postgres', qq{
SELECT count(*), count(*) FILTER (WHERE
    (id BETWEEN 0 AND $start AND price$round = $price)
    OR (id BETWEEN $start+1 AND $end AND price$round = $price + 1
        AND payload = repeat('batch$round', 200))) FROM orders}),
		join('|', $end + 1, $end + 1), "$case\@rows backfill and spilled rows arrived once");
	is($sub->safe_psql('postgres', 'SELECT amount FROM payments WHERE id = 0'),
		10 + $round, "$case\@update non-idempotent update applied once");
	$pub->safe_psql('postgres',
		"ALTER TABLE orders RENAME COLUMN price$round TO amount$round");
	$pub->wait_for_catchup('sales');
	is($sub->safe_psql('postgres', "SELECT amount$round FROM orders WHERE id = 0"),
		$price, "$case\@next subsequent migration uses the recovered definition");
}

$sub->stop;
$pub->stop;
done_testing();
