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

$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sub_demo DISABLE');
$sub->poll_query_until('postgres', q{
SELECT NOT EXISTS (SELECT FROM pg_stat_subscription
                   WHERE subname = 'sub_demo' AND pid IS NOT NULL)})
  or die 'waiting for subscription workers to stop';
$pub->stop;
is($sub->safe_psql('postgres', q{
INSERT INTO orders DEFAULT VALUES RETURNING id;
INSERT INTO tickets DEFAULT VALUES RETURNING id;
}), "4\n20", 'first local writes continue serial and identity with their own increments');
$sub->stop;
done_testing();
