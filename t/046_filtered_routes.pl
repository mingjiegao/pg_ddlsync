# Copyright (c) 2026, PostgreSQL Global Development Group

# Verify actual delivery alongside diagnostics. A working stream can omit
# transactions from a previous hop or particular changes to a single table.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $a = node('a', q{
CREATE PUBLICATION p_biz FOR ALL TABLES;
CREATE PUBLICATION cleanup WITH (publish = 'delete, truncate');
CREATE PUBLICATION direct;
});
my $marker = 'CREATE TABLE beacon (id int PRIMARY KEY)';
my $b = node('b', "$marker; CREATE PUBLICATION relay FOR ALL TABLES");
my $c = node('c', $marker);
my $local = 'WITH (origin = none, copy_data = false)';
subscribe($a, $b, 'ab', 'p_ddl, p_biz, cleanup', $local);
subscribe($b, $c, 'bc', 'p_ddl, relay', $local);

sub filtered
{
	my ($node, $table, $warning, $case, $mode) = @_;
	$mode //= '';
	my ($rc, $out, $err) = $node->psql('postgres',
		"SELECT ddlsync.check_downstream('$table')");
	is($rc, 0, "$case\@success$mode diagnostics are nonfatal");
	is($out, 'f', "$case\@coverage$mode partial coverage");
	like($err, $warning, "$case\@diagnostic$mode identifies the affected slot and filter");
}

sub send_table
{
	my ($table, $id) = @_;
	$a->safe_psql('postgres', qq{
CREATE TABLE $table (id int PRIMARY KEY);
SELECT ddlsync.register_table('$table');
ALTER TABLE $table ADD COLUMN qty int DEFAULT 5;
INSERT INTO $table VALUES ($id);
});
	$a->wait_for_catchup('ab');
	is($b->safe_psql('postgres', "TABLE $table"), "$id|5",
		"ROUTE-11.source\@rows-$table origin = none allows local changes on A");
	$b->safe_psql('postgres', "INSERT INTO beacon VALUES ($id)");
	$b->wait_for_catchup('bc');
	is($c->safe_psql('postgres', 'SELECT max(id) FROM beacon'), $id,
		"ROUTE-11.source\@progress-$table C receives the next local change from B");
}

send_table('earlier', 1);
my $check = q{SELECT ddlsync.check_downstream('earlier')};
is($a->safe_psql('postgres', $check), 't', 'ROUTE-11.source@coverage first hop is covered');
filtered($b, 'earlier', qr/"bc".*origin = none.*origin = any/s, 'ROUTE-11.relay');
$b->safe_psql('postgres', "ALTER PUBLICATION relay SET (publish = 'insert, update')");
filtered($b, 'earlier', qr/"bc".*origin = none.*omits DELETE TRUNCATE/s, 'ROUTE-11.relay', '-combined');
$b->safe_psql('postgres',
	"ALTER PUBLICATION relay SET (publish = 'insert, update, delete, truncate')");
my $absent = q{SELECT to_regclass('earlier') IS NULL, count(*) FROM ddlsync.managed_tables
WHERE relid = to_regclass('earlier')};
is($c->safe_psql('postgres', $absent), 't|0', 'ROUTE-11.relay@absent no upstream table or registration');
$c->safe_psql('postgres', 'ALTER SUBSCRIPTION bc SET (origin = any)');
$b->poll_query_until('postgres', q{
SELECT query LIKE '%origin ''any''%' FROM pg_stat_activity
WHERE backend_type = 'walsender' AND application_name = 'bc'})
  or die 'relay did not reconnect with origin = any';
$b->wait_for_catchup('bc');
is($b->safe_psql('postgres', $check), 't', 'ROUTE-11.restored@coverage relay now forwards upstream changes');
send_table('later', 2);
is($c->safe_psql('postgres', q{
SELECT relid, id, qty FROM ddlsync.managed_tables, later}),
	'later|2|5', 'ROUTE-11.restored@rows new registration, column and row reach C');
is($c->safe_psql('postgres', $absent), 't|0', 'ROUTE-11.restored@history no automatic backfill');

# Reuse C as a direct subscriber. Its complete route cannot cover a gap on B.
$c->safe_psql('postgres', 'DROP SUBSCRIPTION bc');
subscribe($a, $c, 'ac', 'p_ddl, direct', 'WITH (copy_data = false)');
my $rows = 'SELECT * FROM orders ORDER BY id';
sub change_orders
{
	my ($sql, $expected, $case) = @_;
	$a->safe_psql('postgres', $sql);
	$a->wait_for_catchup('ab');
	$a->wait_for_catchup('ac');
	my $source = $a->safe_psql('postgres', $rows);
	my ($id) = split / /, $case;
	is($c->safe_psql('postgres', $rows), $source, "$id-direct the direct stream stays complete");
	is($b->safe_psql('postgres', $rows), $expected, $case);
}

change_orders(q{
CREATE TABLE orders (id int PRIMARY KEY);
ALTER PUBLICATION direct ADD TABLE orders;
ALTER PUBLICATION p_biz SET (publish = 'insert, update');
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1), (2);
DELETE FROM orders WHERE id = 2;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
UPDATE orders SET qty = 6 WHERE id = 1;
}, "1|6\n2|5", 'ROUTE-12.delete@rows DDL and updates arrive while deletes are omitted');
my $coverage = q{SELECT ddlsync.check_downstream('orders')};
filtered($a, 'orders', qr/"ab".*omits DELETE TRUNCATE\./s, 'ROUTE-12.delete');
change_orders(q{
TRUNCATE orders;
INSERT INTO orders VALUES (3, 7);
}, "1|6\n2|5\n3|7", 'ROUTE-12.truncate@rows old rows survive a filtered truncate');

$a->safe_psql('postgres', 'ALTER PUBLICATION cleanup ADD TABLE orders');
is($a->safe_psql('postgres', $coverage), 't', 'ROUTE-12.overlap@coverage complementary publications suffice');
change_orders(q{
DELETE FROM orders WHERE id = 3;
INSERT INTO orders VALUES (4, 8);
}, "1|6\n2|5\n4|8", 'ROUTE-12.overlap@delete new delete arrives without restoring missed changes');
change_orders(q{
ALTER PUBLICATION p_biz SET (publish = 'delete, truncate');
UPDATE orders SET qty = 42 WHERE id = 4;
INSERT INTO orders VALUES (9, 9);
ALTER TABLE orders ADD COLUMN price int DEFAULT 10;
}, "1|6|10\n2|5|10\n4|8|10", 'ROUTE-12.writes@rows DDL arrives without the insert or update');
filtered($a, 'orders', qr/"ab".*omits INSERT UPDATE\./s, 'ROUTE-12.writes');
change_orders(q{
ALTER PUBLICATION p_biz SET (publish = 'insert, update');
ALTER TABLE orders DROP COLUMN price;
TRUNCATE orders;
INSERT INTO orders VALUES (5, 9);
}, '5|9', 'ROUTE-12.overlap@truncate a new truncate reconciles all nodes');

# A missing target row does not abort the transaction. Observe the conflict
# counter separately, then repair the row at a quiet point before more writes.
$b->safe_psql('postgres', 'DELETE FROM orders WHERE id = 5');
change_orders(q{
BEGIN;
ALTER TABLE orders RENAME qty TO units;
UPDATE orders SET units = 19 WHERE id = 5;
INSERT INTO orders VALUES (6, 23);
COMMIT;
}, '6|23', 'ROUTE-12.missing-update@rows the other row arrived');
$b->poll_query_until('postgres', q{
SELECT confl_update_missing = 1 FROM pg_stat_subscription_stats WHERE subname = 'ab'})
  or die 'missing UPDATE conflict was not reported';
is($b->safe_psql('postgres', q{
SELECT apply_error_count, confl_update_missing, units
FROM pg_stat_subscription_stats, orders WHERE subname = 'ab'}),
	'0|1|23', 'ROUTE-12.missing-update@conflict rename committed despite one skipped update');
$b->safe_psql('postgres', 'INSERT INTO orders VALUES (5, 19)');
is($b->safe_psql('postgres', $rows), $a->safe_psql('postgres', $rows),
	'ROUTE-12.missing-update@repair rows reconciled before writes resume');
change_orders('UPDATE orders SET units = units + 1 WHERE id = 5', "5|20\n6|23",
	'ROUTE-12.missing-update@next a fresh update reaches the repaired row');

$_->stop for ($c, $b, $a);
done_testing();
