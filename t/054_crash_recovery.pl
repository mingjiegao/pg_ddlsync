# Copyright (c) 2026, PostgreSQL Global Development Group

# Exercise WAL recovery with both committed and unfinished migrations.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(durable_node subscribe wait_apply_lock check_payment);

my $pub = durable_node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = durable_node('sub', undef, 'max_prepared_transactions = 1');
subscribe($pub, $sub, 'sales', undef,
	'WITH (synchronous_commit = on, disable_on_error = true)');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY);
CREATE TABLE stock (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1);
INSERT INTO payments VALUES (1)});
$pub->wait_for_catchup('sales');

# Checkpoint the unfinished changes, then commit a different migration while
# the subscriber is offline. Both must be resolved by the same recovery.
my $registration = q{SELECT ddlsync.register_table('stock')};
my $registry = 'SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1';
my $writer = $pub->background_psql('postgres');
$writer->query_safe(qq{
BEGIN;
$registration;
INSERT INTO stock VALUES (1);
ALTER TABLE orders ADD COLUMN canceled int DEFAULT 5;
INSERT INTO orders VALUES (2, 8)});
is($writer->query_safe($registry), "orders\npayments\nstock",
	'CRASH-07.registration new registration visible inside unfinished transaction');
target('ALTER SUBSCRIPTION sales DISABLE');
$pub->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'")
  or die 'sales still consuming changes';
publish(q{
CHECKPOINT;
BEGIN;
ALTER TABLE payments ADD COLUMN amount int DEFAULT 10;
INSERT INTO payments VALUES (2, 20);
COMMIT});
$pub->stop('immediate');
eval { $writer->quit; };    # The server closed the connection.
$pub->start;
my $rows = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
is(publish($rows), "1\n1|10\n2|20", 'CRASH-01.uncommitted only the committed migration survived');
is(publish($registry), "orders\npayments", 'CRASH-07.registration no orphaned registration');
is(publish('SELECT count(*) FROM stock'), '0', 'uncommitted stock insert rolled back');
is(target($rows), "1\n1", 'CRASH-02.queued target still has the old schema and data');
target('ALTER SUBSCRIPTION sales ENABLE');
$pub->wait_for_catchup('sales');
is(target($rows), publish($rows), 'CRASH-02.queued committed DDL and write replayed together');
is(target("SELECT to_regclass('stock') IS NULL"), 't', 'aborted registration never replayed');

# A prepared reader keeps its lock even across immediate restarts. The
# apply worker must reach the same blocked statement on every attempt.
sub interrupt_apply
{
	my ($table, $migration, $crashes, $inspect) = @_;
	target(qq{
BEGIN;
LOCK TABLE $table IN ACCESS SHARE MODE;
PREPARE TRANSACTION 'reader'});
	publish("BEGIN; $migration; COMMIT");
	for my $attempt (0 .. $crashes)
	{
		$inspect->(wait_apply_lock($sub, 'sales', $table));
		last if $attempt == $crashes;
		$sub->stop('immediate');
		$sub->start;
	}
	target("ROLLBACK PREPARED 'reader'");
}

interrupt_apply('orders', qq{
$registration;
INSERT INTO stock VALUES (1);
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders VALUES (2, 4);
INSERT INTO payments VALUES (3, 30)}, 1, sub {
	is(target($registry), "orders\npayments",
		'CRASH-03.ddl registration remains invisible while ALTER waits');
});
check_payment($sub, 'sales', 3);
is(target($registry), "orders\npayments\nstock", 'CRASH-07.registration retry enrolled stock once');
is(target('TABLE stock'), '1', 'registration and first write recovered together');
is(target('SELECT * FROM orders ORDER BY id'), "1|3\n2|4", 'CRASH-03.ddl backfill and insert replayed');

interrupt_apply('payments', q{
ALTER TABLE orders ADD COLUMN price int DEFAULT 7;
INSERT INTO orders VALUES (3, 5, 9);
ALTER TABLE payments ADD COLUMN settled boolean DEFAULT false;
INSERT INTO payments VALUES (4, 40, true)}, 2, sub {
	my ($pid) = @_;
	is(target(qq{
SELECT bool_or(mode = 'AccessExclusiveLock'), bool_or(mode = 'RowExclusiveLock')
FROM pg_locks WHERE pid = $pid AND relation = 'orders'::regclass AND granted;
SELECT count(*) FROM pg_attribute WHERE attrelid = 'orders'::regclass AND attname = 'price'}),
		"t|t\n0", 'CRASH-04.transaction worker holds DDL and write locks but new column is invisible');
});
check_payment($sub, 'sales', 4);
is(target($rows), "1|3|7\n2|4|7\n3|5|9\n1|10|f\n2|20|f\n3|30|f\n4|40|t",
	'CRASH-10.repeated one complete transaction after two interrupted replays');

publish(q{
ALTER TABLE orders RENAME price TO cost;
UPDATE orders SET cost = 12 WHERE id = 1;
INSERT INTO payments VALUES (5, 50, true)});
check_payment($sub, 'sales', 5);
is(target($rows), publish($rows), 'subsequent writes reach the recovered tables');
my $report = '\i tools/schema.sql';
is(target($report), publish($report), 'registrations and definitions agree after another migration');
is(target(q{
SELECT apply_error_count, sync_table_error_count, confl_insert_exists, confl_update_missing
FROM pg_stat_subscription_stats WHERE subname = 'sales'}), '0|0|0|0',
	'no apply errors, duplicate inserts or missing updates');

$sub->stop;
$pub->stop;
done_testing();
