# Copyright (c) 2026, PostgreSQL Global Development Group

# A sends shared orders to B and C. B alone receives payments, and forwards
# only orders to D. Observe both excluded destinations after each change.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $tables = q{
CREATE SCHEMA app;
CREATE TABLE app.orders (id int PRIMARY KEY, qty int);
CREATE TABLE app.payments (id int PRIMARY KEY);
};
my $extra = q{
CREATE SCHEMA sales;
CREATE TABLE sales.by_schema (id int PRIMARY KEY, qty int);
CREATE TABLE app.by_table (id int PRIMARY KEY, qty int);
CREATE TABLE app.by_both (id int PRIMARY KEY, qty int);
CREATE TABLE app.by_all (id int PRIMARY KEY, qty int);
};
my $a = node('a', $tables . $extra . q{
CREATE PUBLICATION explicit_tables FOR TABLE app.by_table, app.by_both;
CREATE PUBLICATION by_schema FOR TABLES IN SCHEMA sales;
CREATE PUBLICATION all_tables FOR ALL TABLES EXCEPT (TABLE sales.by_schema, app.by_table);
CREATE PUBLICATION branch FOR TABLE app.orders;
});
my $b = node('b', $tables . $extra . 'CREATE PUBLICATION downstream FOR TABLE app.orders');
my $c = node('c', $tables);
my $d = node('d', $tables);
subscribe($a, $b, 'ab', 'p_ddl, explicit_tables, by_schema, all_tables');
subscribe($a, $c, 'ac', 'p_ddl, branch');
subscribe($b, $d, 'bd', 'p_ddl, downstream');

sub catch_up
{
	$a->wait_for_catchup('ab');
	$a->wait_for_catchup('ac');
	$b->wait_for_catchup('bd', 'replay', $b->lsn('insert'));
}

for my $case (
	['table', 'app.by_table'],
	['schema', 'sales.by_schema'],
	['all-tables', 'app.by_all'],
	['overlapping-publications', 'app.by_both'])
{
	my ($name, $table) = @$case;
	$a->safe_psql('postgres', qq{
SELECT ddlsync.register_table('$table');
ALTER TABLE $table ALTER COLUMN qty SET DEFAULT 42;
INSERT INTO $table (id) VALUES (1);
});
	$a->wait_for_catchup('ab');
	is($b->safe_psql('postgres',
		"SELECT count(*) FROM ddlsync.managed_tables WHERE relid = '$table'::regclass"),
		'1', "ROUTE-01.$name\@registry one registration");
	is($b->safe_psql('postgres',
		"SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = '$table'::regclass"),
		'42', "ROUTE-01.$name\@default the new default is installed");
	is($b->safe_psql('postgres', "SELECT id, qty FROM $table"), '1|42',
		"ROUTE-01.$name\@rows one order uses the new default");
}

$a->safe_psql('postgres', q{
SELECT ddlsync.register_table('app.orders');
SELECT ddlsync.register_table('app.payments');
COMMENT ON TABLE app.orders IS 'source';
BEGIN;
INSERT INTO app.orders VALUES (1, 4);
ALTER TABLE app.orders ADD COLUMN discount int DEFAULT 10;
INSERT INTO app.orders VALUES (2, 5, 50);
ALTER TABLE app.payments ADD COLUMN amount int;
INSERT INTO app.payments VALUES (1, 250);
COMMIT;
});
catch_up();
my $orders = 'SELECT * FROM app.orders ORDER BY id';
my $payments = 'SELECT * FROM app.payments';
is($b->safe_psql('postgres', $orders), "1|4|10\n2|5|50", 'relay received both orders');
is($b->safe_psql('postgres', $payments), '1|250', 'relay also received the payment');
for my $case (['fan-out', $c], ['cascade-with-one-exclusion', $d])
{
	my ($name, $dest) = @$case;
	is($dest->safe_psql('postgres', $orders), "1|4|10\n2|5|50",
		"ROUTE-02.$name\@orders both orders and the discount arrive");
	is($dest->safe_psql('postgres', q{
SELECT count(*) FROM app.payments;
SELECT count(*) FROM pg_attribute WHERE attrelid = 'app.payments'::regclass
  AND attname = 'amount';
SELECT relid FROM ddlsync.managed_tables}), "0\n0\napp.orders",
		"ROUTE-02.$name\@excluded payment registration, column and row stay off this branch");
}

my $comment = q{SELECT obj_description('app.orders'::regclass, 'pg_class')};
for my $case (['terminal', $c], ['relay', $b])
{
	my ($name, $dest) = @$case;
	my ($rc, $out, $err) = $dest->psql('postgres', qq{
SET pg_ddlsync.allow_subscriber_ddl = on;
COMMENT ON TABLE app.orders IS '$name';
RESET pg_ddlsync.allow_subscriber_ddl;
COMMENT ON TABLE app.orders IS 'forbidden';
});
	isnt($rc, 0, "TX-08.$name\@rejected later edit is refused");
	like($err, qr/cannot locally modify.*orders/, "TX-08.$name\@diagnostic the diagnostic identifies orders");
	is($dest->safe_psql('postgres', $comment), $name, "TX-08.$name\@comment local correction remains");
}

$a->safe_psql('postgres', "SELECT ddlsync.unregister_table('app.orders')");
catch_up();
$a->safe_psql('postgres', q{
COMMENT ON TABLE app.orders IS 'local';
INSERT INTO app.orders VALUES (3, 6, 60);
});
catch_up();
is($d->safe_psql('postgres', $comment), 'source',
	'TX-08.relay@downstream neither local edit propagated to the final node');
for my $dest ($a, $b, $c, $d)
{
	my $name = $dest->name;
	is($dest->safe_psql('postgres', q{
SELECT count(*) FROM ddlsync.managed_tables WHERE relid = 'app.orders'::regclass}),
		'0', "ROUTE-07.cascade\@registry-$name registration removed at every hop");
	is($dest->safe_psql('postgres', $orders), "1|4|10\n2|5|50\n3|6|60",
		"ROUTE-07.cascade\@rows-$name native writes continue before detachment");
}
$a->safe_psql('postgres', q{
ALTER PUBLICATION branch DROP TABLE app.orders;
ALTER PUBLICATION all_tables SET ALL TABLES EXCEPT
    (TABLE sales.by_schema, app.by_table, app.orders);
});
$b->safe_psql('postgres', 'ALTER PUBLICATION downstream DROP TABLE app.orders');
$_->stop for ($d, $c, $b, $a);
done_testing();
