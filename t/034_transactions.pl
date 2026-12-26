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
	is(target($orders), '1|4', "TX-01.$end\@pending-orders uncommitted table and rows stay private");
	is(target($payments), '1', "TX-01.$end\@pending-payments uncommitted payment stays private");
	$writer->query_safe($end);
	$writer->quit;
	catch_up();
	my $rows = $end eq 'commit' ? "1|4|10\n2|5|10\n3|6|50" : '1|4';
	my $paid = $end eq 'commit' ? "1\n2" : '1';
	is(target($orders), $rows, "TX-01.$end\@orders both row shapes follow the outcome");
	is(target($payments), $paid, "TX-01.$end\@payments payment has the same outcome");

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
		"TX-06.$finish\@orders table contents after truncate and insert");
	is(target($payments), $paid, "TX-06.$finish\@payments payments are untouched");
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
	'TX-02.base@orders the committed row uses the original definition');
is(target('SELECT * FROM payments_sp'), '1', 'TX-02.base@payments no discarded payment');

for my $mode (qw(one-transaction separate-commits))
{
	my $name = $mode eq 'one-transaction' ? 'single' : 'multi';
	start_orders($name);
	my $table = "orders_$name";
	my @steps = (
		['add', "ALTER TABLE $table ADD COLUMN note int", '{"id":1,"qty":4,"note":null}'],
		['rename', "ALTER TABLE $table RENAME COLUMN note TO tag", '{"id":1,"qty":4,"tag":null}'],
		['update', "UPDATE $table SET tag = 9", '{"id":1,"qty":4,"tag":9}'],
		['drop', "ALTER TABLE $table DROP COLUMN tag", '{"id":1,"qty":4}'],
		['replace', "ALTER TABLE $table ADD COLUMN tag text DEFAULT 'new'", '{"id":1,"qty":4,"tag":"new"}']);
	my $insert = "INSERT INTO $table VALUES (2, 5, 'fresh')";
	if ($mode eq 'one-transaction')
	{
		publish(join('; ', 'BEGIN', (map { $_->[1] } @steps), $insert, 'COMMIT'));
	}
	else
	{
		for my $step (@steps)
		{
			my ($stage, $sql, $expected) = @$step;
			publish($sql);
			catch_up();
			is(target("SELECT row_to_json(o) FROM $table o"), $expected,
				"TX-03.$mode\@$stage visible after $sql");
		}
		publish($insert);
	}
	catch_up();
	is(target("SELECT *, pg_typeof(tag) FROM $table ORDER BY id"),
		"1|4|new|text\n2|5|fresh|text", "TX-03.$mode\@rows reusing a name replaces the old values and type");
}

for my $case (
	['insert', 'INSERT INTO orders_insert VALUES (3, 6, 30);', "1|4|10\n2|5|10\n3|6|30"],
	['update', 'UPDATE orders_update SET cost = 20 WHERE id = 2;', "1|4|10\n2|5|20"],
	['delete', 'DELETE FROM orders_delete WHERE cost = 10 AND id = 2;', '1|4|10'],
	['upsert', q{
INSERT INTO orders_upsert VALUES (2, 5, 20), (3, 6, 30)
ON CONFLICT (id) DO UPDATE SET cost = excluded.cost;}, "1|4|10\n2|5|20\n3|6|30"],
	['merge', q{
MERGE INTO orders_merge o USING (VALUES (2, 5, 20), (3, 6, 30)) s(id, qty, cost)
ON o.id = s.id
WHEN MATCHED THEN UPDATE SET cost = s.cost
WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.qty, s.cost);}, "1|4|10\n2|5|20\n3|6|30"],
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
	is(target(qq{SELECT data_type, column_default FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'orders_$name' AND column_name = 'cost'}),
		'integer|10', "TX-04.$variant\@column cost retains its type and default");
	is(target("SELECT * FROM orders_$name ORDER BY id"), $expected,
		"TX-04.$variant\@rows new definition applies to the exact keys and values");
}

# Keep the application connection and its prepared statement open while
# another session migrates the table.
publish('CREATE ROLE app_writer');
for my $case (
	['add', 'ADD COLUMN cost int DEFAULT 10', 5, '1|11|10'],
	['type', 'ALTER COLUMN qty TYPE bigint', 3000000000, '1|3000000006'])
{
	my ($kind, $change, $delta, $expected) = @$case;
	my $name = "prepared_$kind";
	start_orders($name);
	publish("GRANT SELECT, UPDATE ON orders_$name TO app_writer");
	my $app = $pub->background_psql('postgres');
	$app->query_safe(qq{
SET ROLE app_writer;
PREPARE bump(bigint) AS UPDATE orders_$name SET qty=qty+\$1 WHERE id=1;
EXECUTE bump(2)});
	catch_up();
	my $read = "SELECT * FROM orders_$name";
	is(target($read), '1|6', "TX-09.prepared-$kind\@initial first execution reached the subscriber");
	publish("ALTER TABLE orders_$name $change");
	$app->query_safe("EXECUTE bump($delta)");
	$app->quit;
	catch_up();
	is(target($read), $expected, "TX-09.prepared-$kind\@reused same statement uses the migrated table");
}

# Compare the full document even when the UPDATE sends only changed fields.
start_orders('payload');
my $doc = q{(SELECT jsonb_build_object('data', string_agg(md5(n::text), '' ORDER BY n))
FROM generate_series(1,4000) n)};
publish(qq{
ALTER TABLE orders_payload ADD COLUMN doc jsonb;
UPDATE orders_payload SET doc=$doc WHERE id=1});
catch_up();
is(target("SELECT length(doc->>'data'), doc=$doc FROM orders_payload"), '128000|t',
	'TX-10.unchanged-jsonb@initial the original large document arrives intact');
publish(q{
BEGIN;
ALTER TABLE orders_payload ADD COLUMN cost int DEFAULT 10;
UPDATE orders_payload SET qty=5, cost=20 WHERE id=1;
COMMIT});
catch_up();
is(target("SELECT id, qty, cost, doc=$doc FROM orders_payload"), '1|5|20|t',
	'TX-10.unchanged-jsonb@rows updating other fields preserves the complete document');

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
		isnt($rc, 0, 'TX-05.second-invalid@rejected registration fails');
		like($err, qr/$tables[1].*publication/, 'TX-05.second-invalid@diagnostic diagnostic names the unpublished table');
	}
	else
	{
		is($rc, 0, "TX-05.$variant\@executed both registrations executed") or diag $err;
	}
	publish(join('', map { "COMMENT ON TABLE $_ IS 'tracked';" } @tables));
	catch_up();
	for my $table (@tables)
	{
		my $which = $table eq $tables[0] ? 'first' : 'second';
		my $state = qq{SELECT EXISTS (SELECT FROM ddlsync.managed_tables
    WHERE relid = '$table'::regclass), obj_description('$table'::regclass, 'pg_class')};
		my $active = $variant eq 'commit';
		is($pub->safe_psql('postgres', $state), $active ? 't|tracked' : 'f|tracked',
			"TX-05.$variant\@publisher-$which publisher tracking for $table");
		is(target($state), $active ? 't|tracked' : 'f|',
			"TX-05.$variant\@subscriber-$which subscriber tracking and subsequent change for $table");
	}
}
done_testing();
