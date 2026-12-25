# Copyright (c) 2026, PostgreSQL Global Development Group

# Observe committed order and payment data on both sides of a migration.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz');
my $sub = node('sub');
subscribe($pub, $sub, 'sales');
my $marker = 0;

sub publish
{
	$pub->safe_psql('postgres', shift);
}

sub target
{
	return $sub->safe_psql('postgres', shift);
}

sub catch_up
{
	# In particular, prove progress before asserting that a row is absent.
	++$marker;
	publish("INSERT INTO heartbeat VALUES ($marker)");
	$pub->wait_for_catchup('sales');
	is(target('SELECT max(id) FROM heartbeat'), $marker, 'next write arrived');
}

publish(q{
CREATE TABLE heartbeat (id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE heartbeat;
SELECT ddlsync.register_table('heartbeat');
});

# Fresh tables per transaction keep the rollback and commit paths independent.
sub start_orders
{
	my ($name) = @_;
	publish(qq{
CREATE TABLE orders_$name (id int PRIMARY KEY, qty int);
CREATE TABLE payments_$name (id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE orders_$name, payments_$name;
SELECT ddlsync.register_table('orders_$name');
SELECT ddlsync.register_table('payments_$name');
INSERT INTO orders_$name VALUES (1, 4);
INSERT INTO payments_$name VALUES (1);
});
	$pub->wait_for_catchup('sales');
}

for my $end (qw(commit rollback))
{
	start_orders($end);
	my $orders = "SELECT * FROM orders_$end ORDER BY id";
	my $payments = "SELECT * FROM payments_$end ORDER BY id";
	my $writer = $pub->background_psql('postgres');
	$writer->query_safe(qq{
BEGIN;
INSERT INTO orders_$end VALUES (2, 5);
ALTER TABLE orders_$end ADD COLUMN discount int NOT NULL DEFAULT 10;
INSERT INTO orders_$end VALUES (3, 6, 50);
INSERT INTO payments_$end VALUES (2);
});
	is(target($orders), '1|4', "TX-01.$end uncommitted table and rows stay private");
	is(target($payments), '1', "TX-01.$end uncommitted payment stays private");
	$writer->query_safe($end);
	$writer->quit;
	catch_up();
	my $rows = $end eq 'commit' ? "1|4|10\n2|5|10\n3|6|50" : '1|4';
	my $paid = $end eq 'commit' ? "1\n2" : '1';
	is(target($orders), $rows, "TX-01.$end both row shapes follow the outcome");
	is(target($payments), $paid, "TX-01.$end payment has the same outcome");

	# Keep the order rows and reverse the outcome for the next transaction.
	my $finish = $end eq 'commit' ? 'rollback' : 'commit';
	publish(qq{
BEGIN;
TRUNCATE orders_$end;
INSERT INTO orders_$end (id, qty) VALUES (4, 7);
$finish;
});
	catch_up();
	is(target($orders), $finish eq 'commit' ? '4|7' : $rows,
		"TX-06.$finish table contents after truncate and insert");
	is(target($payments), $paid, "TX-06.$finish payments are untouched");
}

start_orders('sp');
publish(q{
BEGIN;
INSERT INTO orders_sp VALUES (2, 5);
SAVEPOINT before_ddl;
ALTER TABLE orders_sp ADD COLUMN gone int;
INSERT INTO payments_sp VALUES (2);
ROLLBACK TO before_ddl;
UPDATE orders_sp SET qty = 6 WHERE id = 2;
COMMIT;
});
catch_up();
is(target('SELECT * FROM orders_sp ORDER BY id'), "1|4\n2|6",
	'TX-02.base the committed row uses the original definition');
is(target('SELECT * FROM payments_sp'), '1', 'TX-02.base no discarded payment');

for my $mode (qw(one-transaction separate-commits))
{
	my $name = $mode eq 'one-transaction' ? 'single' : 'multi';
	start_orders($name);
	my $table = "orders_$name";
	my $sql = qq{
ALTER TABLE $table ADD COLUMN note int;
ALTER TABLE $table RENAME COLUMN note TO tag;
UPDATE $table SET tag = 9;
ALTER TABLE $table DROP COLUMN tag;
ALTER TABLE $table ADD COLUMN tag text DEFAULT 'new';
INSERT INTO $table VALUES (2, 5, 'fresh');
};
	publish($name eq 'single' ? "BEGIN; $sql COMMIT;" : $sql);
	catch_up();
	is(target("SELECT *, pg_typeof(tag) FROM $table ORDER BY id"),
		"1|4|new|text\n2|5|fresh|text", "TX-03.$mode reusing a name replaces the old values and type");
}

for my $case (
	['insert', 'INSERT INTO orders_insert VALUES (3, 6, 30);', "1|4|10\n2|5|10\n3|6|30"],
	['update', 'UPDATE orders_update SET cost = 20 WHERE id = 2;', "1|4|10\n2|5|20"],
	['delete', 'DELETE FROM orders_delete WHERE cost = 10 AND id = 2;', '1|4|10'],
	['bulk-copy', "COPY orders_bulk_copy FROM STDIN;\n3\t6\t30\n4\t7\t40\n\\.\n",
	 "1|4|10\n2|5|10\n3|6|30\n4|7|40"])
{
	my ($variant, $write, $expected) = @$case;
	(my $name = $variant) =~ tr/-/_/;
	start_orders($name);
	publish(qq{
INSERT INTO orders_$name VALUES (2, 5);
BEGIN;
ALTER TABLE orders_$name ADD COLUMN cost int DEFAULT 10;
$write
COMMIT;
});
	catch_up();
	is(target("SELECT * FROM orders_$name ORDER BY id"), $expected,
		"TX-04.$variant new definition applies to the exact keys and values");
}

for my $variant (qw(commit rollback second-invalid))
{
	my $invalid = $variant eq 'second-invalid';
	(my $suffix = $variant) =~ tr/-/_/;
	my @tables = ("first_$suffix", "second_$suffix");
	my $create = join('', map { "CREATE TABLE $_ (id int PRIMARY KEY);" } @tables);
	$_->safe_psql('postgres', $create) for ($pub, $sub);
	my $published = $invalid ? $tables[0] : join(', ', @tables);
	publish("ALTER PUBLICATION p_biz ADD TABLE $published");
	my $sql = join('', map { "SELECT ddlsync.register_table('$_');" } @tables);
	my $finish = $variant eq 'rollback' ? 'ROLLBACK' : 'COMMIT';
	my ($rc, $out, $err) = $pub->psql('postgres', "BEGIN; $sql $finish;");
	if ($invalid)
	{
		isnt($rc, 0, 'TX-05.second-invalid registration fails');
		like($err, qr/$tables[1].*publication/, 'diagnostic names the unpublished table');
	}
	else
	{
		is($rc, 0, "TX-05.$variant both registrations executed") or diag $err;
	}
	publish(join('', map { "COMMENT ON TABLE $_ IS 'tracked';" } @tables));
	catch_up();
	for my $table (@tables)
	{
		my $state = qq{SELECT EXISTS (SELECT FROM ddlsync.managed_tables
    WHERE relid = '$table'::regclass), obj_description('$table'::regclass, 'pg_class')};
		my $active = $variant eq 'commit';
		is($pub->safe_psql('postgres', $state), $active ? 't|tracked' : 'f|tracked',
			"TX-05.$variant publisher tracking for $table");
		is(target($state), $active ? 't|tracked' : 'f|',
			"TX-05.$variant subscriber tracking and subsequent change for $table");
	}
}
done_testing();
