# Copyright (c) 2026, PostgreSQL Global Development Group

# Interrupt a relay while its apply worker has modified one table and is
# waiting to replay DDL on another. The leaf reconnects using its
# original slot on the relay.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(durable_node subscribe wait_apply_lock check_payment);

my $publication = 'CREATE PUBLICATION p_biz FOR ALL TABLES';
my $a = durable_node('a', $publication);
my $b = durable_node('b', $publication);
my $c = durable_node('c');
my $options = 'WITH (synchronous_commit = on)';
subscribe($a, $b, 'ab', undef, $options);
subscribe($b, $c, 'bc', undef, $options);

sub publish { return $a->safe_psql('postgres', shift); }
sub delivered
{
	my ($id) = @_;
	check_payment($b, 'ab', $id);
	check_payment($c, 'bc', $id);
}

publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY, amount int DEFAULT 0);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (0);
INSERT INTO payments VALUES (0, 0)});
delivered(0);

my $amount = 'SELECT amount FROM payments WHERE id = 0';
my $data = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
my $report = '\i tools/schema.sql';
my $events = 'SELECT event_id FROM ddlsync.ddl_channel ORDER BY event_id';
for my $id (1, 2)
{
	my $both = $id == 2;
	my $case = $both ? 'CRASH-09.both' : 'CRASH-08.relay';
	my $column = $both ? 'tax' : 'fee';
	my $before = publish($data);
	my $reader = $b->background_psql('postgres');
	$reader->query_safe('BEGIN; SELECT count(*) FROM orders');
	publish(qq{
BEGIN;
UPDATE payments SET amount = amount + 1 WHERE id = 0;
ALTER TABLE orders ADD COLUMN $column int DEFAULT $id;
INSERT INTO orders (id, $column) VALUES ($id, $id + 10);
INSERT INTO payments (id) VALUES ($id);
COMMIT});
	my $pid = wait_apply_lock($b, 'ab', 'orders');
	is($b->safe_psql('postgres', qq{
SELECT EXISTS (SELECT FROM pg_locks WHERE pid = $pid AND relation = 'payments'::regclass
    AND granted AND mode = 'RowExclusiveLock')}), 't', "$case relay started the update");
	is($b->safe_psql('postgres', $amount), $id - 1, "$case update is not visible on the relay");
	is($c->safe_psql('postgres', $data), $before, "$case no partial transaction reached the leaf");

	$b->stop('immediate');
	eval { $reader->quit; };    # The crash closed this session.
	$a->stop('immediate') if $both;
	$a->start if $both;
	$b->start;
	delivered($id);

	is(publish($amount), $id, "$case committed update survived on the source");
	is($b->safe_psql('postgres', $events), publish($events),
		"$case relay forwarded each original event exactly once");
	is($c->safe_psql('postgres', $events), '', "$case leaf did not forward events");
	my $expected = publish($data);
	my $schema = publish($report);
	for my $node ($b, $c)
	{
		is($node->safe_psql('postgres', $data), $expected,
			"$case all rows applied once on " . $node->name);
		is($node->safe_psql('postgres', $report), $schema,
			"$case registrations and schema on " . $node->name);
	}

	my $marker = 10 + $id;
	publish("UPDATE orders SET $column = $marker + 1 WHERE id = $id;
INSERT INTO payments (id) VALUES ($marker)");
	delivered($marker);
	is($_->safe_psql('postgres', "SELECT $column FROM orders WHERE id = $id"),
		$marker + 1, "$case fresh update on " . $_->name) for ($b, $c);
}

$_->stop for ($c, $b, $a);
done_testing();
