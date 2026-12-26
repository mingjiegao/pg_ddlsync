# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 's');

$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE heartbeat (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('heartbeat');
});
$pub->wait_for_catchup('s');

# Local capture settings also reach new apply workers after a restart.
$sub->append_conf('postgresql.conf', 'pg_ddlsync.enabled = off');
$sub->restart;
$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE orders ADD COLUMN qty int;
INSERT INTO heartbeat VALUES (1);
COMMIT;
});
$pub->wait_for_catchup('s');
my $columns = q{SELECT attname FROM pg_attribute
  WHERE attrelid = 'orders'::regclass AND attnum > 0 ORDER BY attnum};
is($sub->safe_psql('postgres', $columns), "id\nqty",
	'ROUTE-10.local-capture-off@column turning off local capture still replays incoming DDL')
  or BAIL_OUT('subscriber acknowledged a missing column');
is($sub->safe_psql('postgres', 'SELECT * FROM heartbeat'), '1',
	'ROUTE-10.local-capture-off@rows the transaction commits its business row too');

$sub->append_conf('postgresql.conf', 'pg_ddlsync.enabled = on');
$sub->restart;
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION s DISABLE');
$sub->poll_query_until('postgres', q{
SELECT NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subname = 's' AND pid IS NOT NULL)})
  or die 'subscription did not stop';
$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE orders ADD COLUMN price int;
INSERT INTO orders VALUES (1, 2, 3);
COMMIT;
});
is($sub->safe_psql('postgres', $columns), "id\nqty",
	'ROUTE-10.disable-enable@paused-column pausing the subscription queues the schema change');
is($sub->safe_psql('postgres', 'SELECT count(*) FROM orders'), '0',
	'ROUTE-10.disable-enable@paused-rows the new order is queued too');
$pub->poll_query_until('postgres', q{
SELECT NOT active FROM pg_replication_slots WHERE slot_name = 's'})
  or die 'publisher did not release the disabled slot';
my ($ret, $msg, $err) = $pub->psql('postgres', "SELECT ddlsync.check_downstream('orders')");
isnt($ret, 0, 'ROUTE-09.offline-slot@rejected disabled subscriber cannot verify coverage');
like($err, qr/slot "s"/, 'ROUTE-09.offline-slot@diagnostic the diagnostic identifies the offline slot');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION s ENABLE');
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', $columns), $pub->safe_psql('postgres', $columns),
	'ROUTE-10.disable-enable@column resuming catches up to the same schema');
is($sub->safe_psql('postgres', 'SELECT * FROM orders'), '1|2|3',
	'ROUTE-10.disable-enable@rows the queued order uses the new column');

$pub->safe_psql('postgres', q{
CREATE INDEX qty_idx ON orders(qty);
ALTER TABLE qty_idx RENAME TO qty_v2;
ALTER INDEX qty_v2 RENAME TO qty_v3;
});
$pub->wait_for_catchup('s');
my $renames = q{SELECT count(*) FROM ddlsync.ddl_channel
  WHERE ddl_sql LIKE 'ALTER INDEX % RENAME TO %'};
is($pub->safe_psql('postgres', $renames), '2', 'each index spelling emits one rename');
is($sub->safe_psql('postgres', "SELECT to_regclass('qty_v3')"), 'qty_v3',
	'index renames use the actual target kind') or BAIL_OUT('cannot drop missing index');
$pub->safe_psql('postgres', q{
DROP INDEX qty_v3;
ALTER INDEX orders RENAME TO purchases;
ALTER TABLE purchases RENAME TO orders;
CREATE TABLE local_only (v int);
CREATE INDEX local_idx ON local_only(v);
ALTER TABLE local_idx RENAME TO local_idx2;
INSERT INTO heartbeat VALUES (2);
});
$pub->wait_for_catchup('s');
is($pub->safe_psql('postgres', $renames), '2', 'unmanaged index stays local');
is($sub->safe_psql('postgres',
	q{SELECT to_regclass('qty_v3'), to_regclass('orders'), max(id) FROM heartbeat}),
	'|orders|2', 'DROP, table renames and unrelated DML all reach the subscriber');

# Pin the number of events independently of whether replay succeeds.
my $events = q{SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type = 'ddl'};
my $before = $pub->safe_psql('postgres', $events);
$pub->safe_psql('postgres', 'ALTER TABLE orders SET (fillfactor = 75)');
is($pub->safe_psql('postgres', q{
SELECT reloptions FROM pg_class WHERE oid = 'orders'::regclass}), '{fillfactor=75}',
	'local storage change executes');
is($pub->safe_psql('postgres', $events), $before, 'local command emits no event');
$pub->safe_psql('postgres', q{
ALTER TABLE orders ADD COLUMN tax int DEFAULT 1, ADD COLUMN note text;
ALTER TABLE orders RENAME COLUMN note TO memo;
});
$pub->wait_for_catchup('s');
is($pub->safe_psql('postgres', $events), $before + 3,
	'two subcommands and one rename emit exactly three events');
is($sub->safe_psql('postgres', $columns), "id\nqty\nprice\ntax\nmemo",
	'replay creates the columns before renaming one');
$pub->safe_psql('postgres', 'CREATE SCHEMA other');
my ($failed) = $pub->psql('postgres', 'ALTER TABLE orders SET SCHEMA other');
isnt($failed, 0, 'unsupported schema move fails');
is($pub->safe_psql('postgres', $events), $before + 3,
	'a rejected change emits no event');

# Local TRUNCATE is a data operation, but can still break replication.
$sub->safe_psql('postgres', 'CREATE TABLE scratch (n int); INSERT INTO scratch VALUES (1)');
for my $case (
	['alter', 'ALTER TABLE orders ADD COLUMN local_note text'],
	['drop', 'DROP TABLE orders'],
	['truncate', 'TRUNCATE orders'],
	['truncate-with-local-table', 'TRUNCATE scratch, orders'])
{
	my ($name, $sql) = @$case;
	my ($rc, $out, $error) = $sub->psql('postgres', $sql);
	isnt($rc, 0, "TX-07.$name\@rejected local change is rejected");
	like($error, qr/cannot locally modify.*orders/, "TX-07.$name\@diagnostic identifies the target");
}
$pub->safe_psql('postgres', 'UPDATE orders SET qty = 7 WHERE id = 1');
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', 'SELECT * FROM orders'), '1|7|3|1|',
	'the original definition accepts a publisher update after all rejected edits');
my $counts = 'SELECT (SELECT count(*) FROM scratch), (SELECT count(*) FROM orders)';
is($sub->safe_psql('postgres', $counts), '1|1', 'TX-07.truncate-with-local-table@unchanged both tables survive a rejected TRUNCATE');
$sub->safe_psql('postgres', 'TRUNCATE scratch');
is($sub->safe_psql('postgres', $counts), '0|1', 'unmanaged table can be truncated locally');
$pub->safe_psql('postgres', 'CREATE ROLE operator_role');
my $truncate = 'SET ROLE operator_role; TRUNCATE orders';
my ($denied, undef, $detail) = $pub->psql('postgres', $truncate);
isnt($denied, 0, 'TX-06.denied@rejected unprivileged role cannot truncate');
like($detail, qr/permission denied for table orders/, 'TX-06.denied@diagnostic ordinary PostgreSQL error');
is($pub->safe_psql('postgres', 'SELECT count(*) FROM orders'), '1', 'TX-06.denied@unchanged original row survives');
$pub->safe_psql('postgres', "GRANT TRUNCATE ON orders TO operator_role; $truncate");
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', $counts), '0|0', 'TX-06.delegated@rows publisher TRUNCATE still replicates');

$sub->stop;
$pub->stop;
done_testing();
