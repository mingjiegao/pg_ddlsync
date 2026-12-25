# Copyright (c) 2026, PostgreSQL Global Development Group

# Hold the binary copy on an uncommitted key while new writes reach WAL.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $schema = q{
CREATE TYPE phase AS ENUM ('open', 'paid');
CREATE TABLE orders (id int PRIMARY KEY, state phase, items int[], metadata jsonb, raw bytea);
};
my $a = node('a', $schema . 'CREATE PUBLICATION p_biz');
my $b = node('b', $schema);
subscribe($a, $b, 'ab', undef, 'WITH (binary = true)');
$a->safe_psql('postgres', q{
INSERT INTO orders VALUES (1, 'open', '[0:1]={4,8}', '{"old":true}', '\x00ff');
ALTER PUBLICATION p_biz ADD TABLE orders;
});

my $gate = $b->background_psql('postgres');
$gate->query_safe('BEGIN; INSERT INTO orders (id) VALUES (1)');
my $pid = $gate->query_safe('SELECT pg_backend_pid()');
$b->safe_psql('postgres', 'ALTER SUBSCRIPTION ab REFRESH PUBLICATION');
$b->poll_query_until('postgres', qq{
SELECT EXISTS (SELECT FROM pg_stat_subscription
 WHERE relid = 'orders'::regclass AND $pid = ANY(pg_blocking_pids(pid)))})
  or die 'initial copy did not reach the uncommitted key';

$a->safe_psql('postgres', q{
UPDATE orders SET state = 'paid' WHERE id = 1;
INSERT INTO orders VALUES (2, 'open', '{1,2}', '{"new":1}', '\x0041');
});
my $register = q{SELECT ddlsync.register_table('orders')};
my ($rc, $out, $err) = $a->psql('postgres', "SET lock_timeout = '250ms'; $register");
isnt($rc, 0, 'JOIN-12.during-copy registration cannot overtake COPY');
like($err, qr/lock timeout/, 'COPY still holds the source table lock');
my $registered = q{SELECT count(*) FROM ddlsync.managed_tables WHERE relid = 'orders'::regclass};
is($_->safe_psql('postgres', $registered), '0', 'no premature registration') for ($a, $b);

$gate->query_safe('ROLLBACK');
$gate->quit;
$b->wait_for_subscription_sync($a, 'ab');
$b->poll_query_until('postgres', q{
SELECT srsubstate = 'r' FROM pg_subscription_rel WHERE srrelid = 'orders'::regclass})
  or die 'orders never reached READY';
my $rows = 'SELECT * FROM orders ORDER BY id';
is($b->safe_psql('postgres', $rows), $a->safe_psql('postgres', $rows),
	'JOIN-12.after-copy initial row, concurrent update and new row match');

my $binary = q{SELECT query LIKE '%binary%' FROM pg_stat_activity
WHERE backend_type = 'walsender' AND application_name = 'ab'};
is($a->safe_psql('postgres', $binary), 't', 'sender streams in binary mode');
$a->safe_psql('postgres', qq{
$register;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders VALUES (3, 'paid', '[2:3]={7,9}', '{"v":2}', '\\x00ff', 5);
});
$a->wait_for_catchup('ab');
is($_->safe_psql('postgres', $registered), '1', 'JOIN-12.after-copy registered once') for ($a, $b);
is($b->safe_psql('postgres', $rows), $a->safe_psql('postgres', $rows),
	'ROUTE-13.binary history, typed values and post-migration insert match');

$b->safe_psql('postgres', 'ALTER SUBSCRIPTION ab SET (binary = false)');
$a->poll_query_until('postgres', $binary, 'f')
  or die 'sender did not switch to text';
$a->safe_psql('postgres', q{
BEGIN;
ALTER TABLE orders RENAME qty TO units;
UPDATE orders SET units = 12, raw = '\x0080' WHERE id = 2;
INSERT INTO orders VALUES (4, 'open', '{42}', '{"v":3}', '\x61ff', 4);
COMMIT;
});
$a->wait_for_catchup('ab');
my $values = 'SELECT id, state, items, metadata, raw, units FROM orders ORDER BY id';
is($b->safe_psql('postgres', $values), $a->safe_psql('postgres', $values),
	'ROUTE-13.text rename, update and new row match after switching modes');

$b->stop;
$a->stop;
done_testing();
