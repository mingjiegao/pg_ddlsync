# Copyright (c) 2026, PostgreSQL Global Development Group

# COMMIT must preserve each migration's scope, independent of later SETs.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz; CREATE PUBLICATION p_pay');
$pub->append_conf('postgresql.conf', 'max_prepared_transactions = 10');
$pub->restart;
my $shop = node('shop');
my $bank = node('bank');
subscribe($pub, $shop, 'sales');
subscribe($pub, $bank, 'payments', 'p_ddl, p_pay');
$pub->safe_psql('postgres', q{
CREATE TABLE orders(id int PRIMARY KEY);
CREATE TABLE items(id int PRIMARY KEY);
CREATE TABLE bills(id int PRIMARY KEY);
CREATE TABLE receipts(id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE orders, items, receipts;
ALTER PUBLICATION p_pay ADD TABLE bills, receipts;
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('items');
SELECT ddlsync.register_table('bills');
SELECT ddlsync.register_table('receipts');
INSERT INTO orders VALUES(1)});
$pub->wait_for_catchup($_) for qw(sales payments);

# Allow local prepared transactions for DML even with guarded DDL enabled.
# PREPARE must not discard checks preserved by releasing a savepoint.
my $sales = "SET LOCAL pg_ddlsync.required_ddl_slots = 'sales';";
my $all = 'SET LOCAL pg_ddlsync.require_ready_ddl = on;';
my $qty = 'ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;';
my ($rc, undef, $error) = $pub->psql('postgres', qq{
BEGIN;
INSERT INTO orders VALUES(2);
SAVEPOINT trial;
$sales
$qty
RELEASE trial;
RESET pg_ddlsync.required_ddl_slots;
PREPARE TRANSACTION 'migration'});
isnt($rc, 0, 'ROUTE-15.prepare@rejected guarded migration cannot be prepared for later commit');
like($error, qr/cannot prepare a transaction containing guarded pg_ddlsync DDL/,
	'ROUTE-15.prepare@diagnostic PREPARE explains the unsupported migration');
# Release the prepared locks if the guard regresses.
$pub->safe_psql('postgres', "ROLLBACK PREPARED 'migration'") if $rc == 0;
is($pub->safe_psql('postgres', 'TABLE orders'), '1', 'ROUTE-15.prepare@unchanged failed PREPARE rolled back DDL and DML');
$pub->safe_psql('postgres', qq{
BEGIN;
$all
INSERT INTO orders VALUES(2);
PREPARE TRANSACTION 'dml'});
$pub->safe_psql('postgres', q{COMMIT PREPARED 'dml'});
$pub->safe_psql('postgres', qq{
BEGIN;
$sales
SAVEPOINT trial;
$qty
ROLLBACK TO trial;
INSERT INTO orders VALUES(3);
PREPARE TRANSACTION 'after_rollback'});
$pub->safe_psql('postgres', q{COMMIT PREPARED 'after_rollback'});
$pub->wait_for_catchup('sales');
is($shop->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1\n2\n3",
	'ROUTE-15.dml@rows DML can be prepared before and after a cancelled migration');

# A skipped command produces no migration to recheck at COMMIT PREPARED.
$pub->safe_psql('postgres', qq{
BEGIN;
$sales
ALTER TABLE orders ADD COLUMN IF NOT EXISTS id int,
    DROP COLUMN IF EXISTS missing, DROP CONSTRAINT IF EXISTS absent;
CREATE INDEX IF NOT EXISTS orders_pkey ON orders(id);
INSERT INTO orders VALUES(4);
PREPARE TRANSACTION 'noop'});
$pub->safe_psql('postgres', q{COMMIT PREPARED 'noop'});
$pub->wait_for_catchup('sales');
is($shop->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1\n2\n3\n4",
	'ROUTE-15.noop@rows skipped ALTER and index creation leave preparable DML');

# Each removal sees a second route until the other node commits its change.
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_extra FOR TABLE orders');
$shop->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ADD PUBLICATION p_extra WITH (copy_data=false)');
sub wait_sales_route
{
	my ($extra) = @_;
	$pub->poll_query_until('postgres', qq{
SELECT EXISTS (SELECT FROM pg_stat_replication r JOIN pg_stat_activity a USING (pid)
 WHERE r.application_name='sales' AND r.state='streaming' AND a.query LIKE '%p_biz%'
   AND (a.query LIKE '%p_extra%') = $extra)})
	  or die 'sales sender did not adopt the new publication list';
}
wait_sales_route('true');
my $change = $pub->background_psql('postgres', on_error_stop => 0);
$change->query_safe(qq{
BEGIN;
$sales
COMMENT ON TABLE orders IS 'pending';
ALTER PUBLICATION p_biz DROP TABLE orders});
$shop->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DROP PUBLICATION p_extra WITH (copy_data=false)');
wait_sales_route('false');
my ($result) = $change->query("COMMIT;\n\\echo :SQLSTATE");
$change->quit;
is($result, '55000', 'ROUTE-15.concurrent@state commit must preserve a route to the changed table');
$pub->safe_psql('postgres', 'INSERT INTO orders VALUES (5)');
$pub->wait_for_catchup('sales');
for my $node ($pub, $shop)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', q{
SELECT obj_description('orders'::regclass), count(*) FROM orders WHERE id=5}),
		'|1', "ROUTE-15.concurrent\@rows-$name no comment and one fresh row on $name");
}
BAIL_OUT('lost the sales route') if $result ne '55000';
$pub->safe_psql('postgres', 'DROP PUBLICATION p_extra');

# Unguarded DDL keeps its original two-phase behavior.
$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE items ADD COLUMN original int;
PREPARE TRANSACTION 'unguarded'});
$pub->safe_psql('postgres', q{COMMIT PREPARED 'unguarded'});
$pub->wait_for_catchup('sales');
is($shop->safe_psql('postgres', q{
SELECT count(*) FROM pg_attribute WHERE attrelid='items'::regclass AND attname='original'}),
	'1', 'ROUTE-15.unguarded@rows offline-capable DDL can be committed in another session');

# Both orders commands initially observe only sales. The second also needs
# unrelated slots to remain ready. Do not fold it into the explicit check.
my $mixed = $pub->background_psql('postgres', on_error_stop => 0);
$mixed->query_safe(qq{
BEGIN;
$sales
$qty
RESET pg_ddlsync.required_ddl_slots;
$all
ALTER TABLE orders RENAME COLUMN qty TO amount;
RESET pg_ddlsync.require_ready_ddl});
my $scoped = $pub->background_psql('postgres');
$scoped->query_safe(qq{
BEGIN;
$sales
ALTER TABLE items ADD COLUMN cost int;
SAVEPOINT trial;
RESET pg_ddlsync.required_ddl_slots;
$all
ALTER TABLE items ADD COLUMN discarded int;
ROLLBACK TO trial;
RESET pg_ddlsync.required_ddl_slots;
$all
SET LOCAL client_min_messages = warning;
CREATE INDEX IF NOT EXISTS items_pkey ON items(id)});

# Rolling back the inner scope must leave the outer payments requirement.
my $outer = $pub->background_psql('postgres', on_error_stop => 0);
$outer->query_safe(qq{
BEGIN;
SET LOCAL pg_ddlsync.required_ddl_slots = 'payments';
ALTER TABLE bills ADD COLUMN paid int;
SAVEPOINT trial;
$all
RESET pg_ddlsync.required_ddl_slots;
ALTER TABLE bills ADD COLUMN discarded int;
ROLLBACK TO trial;
RESET pg_ddlsync.required_ddl_slots});
my $fanout = $pub->background_psql('postgres', on_error_stop => 0);
$fanout->query_safe("BEGIN; $all ALTER TABLE receipts ADD COLUMN amount int");
$bank->safe_psql('postgres', 'ALTER SUBSCRIPTION payments DISABLE');
$pub->poll_query_until('postgres',
	q{SELECT NOT active FROM pg_replication_slots WHERE slot_name='payments'})
  or die 'payments still connected';
for my $case (['mixed', $mixed], ['outer', $outer])
{
	my ($name, $session) = @$case;
	my ($state, $failed) = $session->query("COMMIT;\n\\echo :SQLSTATE");
	$session->quit;
	ok($failed, "ROUTE-15.$name\@rejected $name transaction rejects an inactive destination");
	is($state, '55000', "ROUTE-15.$name\@state the original readiness policy survives");
}
$scoped->query_safe('COMMIT');
$scoped->quit;
$pub->wait_for_catchup('sales');
is($shop->safe_psql('postgres', q{
SELECT attname FROM pg_attribute WHERE attrelid='items'::regclass AND attnum>0 ORDER BY attnum}),
	"id\noriginal\ncost", 'ROUTE-15.scoped@rows rollback and skipped index leave no broader requirement');

# The current set of slots is now ready, but a matching stream seen by
# the original ALTER disappeared entirely.
$pub->safe_psql('postgres', q{SELECT pg_drop_replication_slot('payments')});
my ($state, $failed) = $fanout->query("COMMIT;\n\\echo :SQLSTATE");
$fanout->quit;
ok($failed, 'ROUTE-15.disappeared@rejected slot removal aborts the pending fan-out migration');
is($state, '55000', 'ROUTE-15.disappeared@state one remaining slot cannot replace two original matches');
is($pub->safe_psql('postgres', q{
SELECT table_name FROM ddlsync.ddl_channel WHERE op_type='ddl' ORDER BY table_name}),
	"items\nitems", 'ROUTE-15.disappeared@events only the unguarded and explicitly scoped migrations committed');

$bank->stop;
$shop->stop;
$pub->stop;
done_testing();
