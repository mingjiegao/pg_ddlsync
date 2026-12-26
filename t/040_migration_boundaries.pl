# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

# C and pg_unicode_fast lowercase the same accented capital differently.
my @init = (extra => ['--encoding=UTF8', '--locale=C']);
my $domain = 'CREATE DOMAIN product_name AS text COLLATE pg_catalog.pg_unicode_fast';
my $pub = node('pub', "$domain; CREATE PUBLICATION p_biz FOR ALL TABLES", @init);
my $sub = node('sub', $domain, @init);
subscribe($pub, $sub, 'migrate', undef, 'WITH (disable_on_error = true)');

sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
my $marker = 0;
sub progress
{
	++$marker;
	publish("INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'migrate', $marker, shift);
}

my $first = q{U&'\00C9t\00E9'};
my $second = q{U&'\00C9TOILE'};
for my $path (qw(register add convert inherit))
{
	my $table = "products_$path";
	my $id = "DOMAIN-01.$path";
	my $type = $path eq 'inherit' ? 'product_name' : 'product_name COLLATE "default"';
	my $columns = $path eq 'add' ? '' : $path eq 'convert' ? ', name text' : ", name $type";
	publish(qq{
CREATE TABLE $table (id int PRIMARY KEY $columns);
SELECT ddlsync.register_table('$table')});
	if ($path eq 'add')
	{
		publish(qq{
INSERT INTO $table VALUES (1);
ALTER TABLE $table ADD COLUMN name $type DEFAULT $first});
	}
	else
	{
		publish("INSERT INTO $table VALUES (1, $first)");
		publish("ALTER TABLE $table ALTER COLUMN name TYPE $type") if $path eq 'convert';
	}
	publish(qq{
ALTER TABLE $table ADD COLUMN norm text GENERATED ALWAYS AS (lower(name)) STORED;
INSERT INTO $table VALUES (2, $second)});
	progress();

	my $collation = $path eq 'inherit' ? 'pg_unicode_fast' : '"default"';
	my $rows = qq{
SELECT id, pg_collation_for(name),
       name = CASE id WHEN 1 THEN $first ELSE $second END,
       norm = lower((CASE id WHEN 1 THEN $first ELSE $second END) COLLATE $collation)
FROM $table ORDER BY id};
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', $rows),
			"1|$collation|t|t\n2|$collation|t|t",
			"$id\@values-" . $node->name . " preserves the collation and both generated values");
	}
}

# PostgreSQL stores the declared dimension count separately from the type.
publish('CREATE TABLE template_grid (id int, cells integer[])');
for my $case (
	['register', 'grid', '(id int PRIMARY KEY, cells integer[][])', 2],
	['like', 'copied', '(LIKE template_grid)', 0],
	['ctas', 'derived', 'AS SELECT 1 AS id, ARRAY[1] AS cells WITH NO DATA', 0])
{
	my ($key, $table, $create, $dimensions) = @$case;
	my $id = "ARRAY-01.$key";
	publish("CREATE TABLE $table $create");
	my $register = "SELECT ddlsync.register_table('$table')";
	my ($rc, undef, $err) = $pub->psql('postgres', $register);
	isnt($rc, 0, "$id\@refused refuses an unsupported declaration");
	like($err, qr/array declaration.*"cells".*$dimensions declared dimensions/s,
		"$id\@error identifies the column and dimension count");
	progress();
	is(publish("SELECT count(*) FROM ddlsync.managed_tables WHERE relid='$table'::regclass"),
		'0', "$id\@registry no local registration");
	is(target("SELECT to_regclass('$table') IS NULL"), 't', "$id\@absent no target table");
	my $schema = "\\set table public.$table\n\\i tools/schema.sql";
	like(publish($schema), qr/"column cells", "array dimensions", "$dimensions"/,
		"$id\@report the schema report identifies the declared dimensions");

	# A single declared dimension still allows multidimensional values.
	publish(qq{
ALTER TABLE $table ALTER COLUMN cells TYPE integer[];
$register;
INSERT INTO $table VALUES (1,ARRAY[[1,2],[3,4]])});
	progress();
	is(target("SELECT id, array_ndims(cells), cells FROM $table"),
		'1|2|{{1,2},{3,4}}', "ARRAY-01.value\@after-$key all four elements arrive");
	like(target($schema), qr/"column cells", "array dimensions", "1"/,
		"$id\@declaration the array value does not change the declaration");
}

publish(q{
CREATE TABLE vectors(id int PRIMARY KEY, oids oidvector, keys int2vector);
SELECT ddlsync.register_table('vectors');
INSERT INTO vectors VALUES (1, '22 33', '4 5');
ALTER TABLE grid ADD COLUMN note text DEFAULT 'old'});
progress();
is(target('SELECT * FROM vectors'), '1|22 33|4 5', 'plain catalog vectors keep their own types');
my $grid = q{SELECT id, array_ndims(cells), cells, note FROM grid ORDER BY id};
my $report = "\\set table public.grid\n\\i tools/schema.sql";
# Every rejected migration must leave the whole table intact, even with
# another valid subcommand in the statement.
my $before = publish("$report\n$grid");
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $count = publish($events);
my $dims = qr/unsupported array declaration.*"cells/;
my $deferred = qr/deferrable constraints.*"code"/i;
my $split = qr/column "note".*separate ALTER TABLE statements/s;
for my $case (
	['ARRAY-01.add', 'ADD COLUMN v int, ADD COLUMN cells2 integer[][]', $dims],
	['ARRAY-01.convert', 'ALTER COLUMN cells TYPE integer[][]', $dims],
	['KEY-07.unique', 'ADD COLUMN code text UNIQUE DEFERRABLE INITIALLY DEFERRED', $deferred],
	['KEY-07.primary', 'DROP CONSTRAINT grid_pkey, ADD COLUMN code int DEFAULT 7 PRIMARY KEY DEFERRABLE', $deferred],
	['KEY-07.deferred', 'ADD COLUMN code int UNIQUE INITIALLY DEFERRED', $deferred],
	['MIX-19.rekey', 'DROP COLUMN id, ADD COLUMN id int, ADD PRIMARY KEY (id)',
	 qr/column "id".*separate ALTER TABLE statements/s],
	['MIX-15.replace', 'DROP COLUMN note, ADD COLUMN note integer DEFAULT 10', $split],
	['MIX-15.default', 'ADD COLUMN price int, ALTER COLUMN price SET DEFAULT 9',
	 qr/column "price".*separate ALTER TABLE statements/s],
	['MIX-15.not-null', 'ADD COLUMN qty int DEFAULT 4, ALTER COLUMN qty SET NOT NULL',
	 qr/column "qty".*separate ALTER TABLE statements/s])
{
	my ($id, $alter, $reason) = @$case;
	my ($ret, undef, $message) = $pub->psql('postgres', "ALTER TABLE grid $alter");
	isnt($ret, 0, "$id\@refused rejects the statement");
	like($message, $reason, "$id\@error explains the restriction");
	is(publish($events), $count, "$id\@events emits no event");
	progress("$id\@progress later payment arrives once");
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', "$report\n$grid"), $before,
			"$id\@unchanged-" . $node->name . " preserves rows and definition");
	}
}

publish(q{
BEGIN;
ALTER TABLE grid DROP COLUMN note;
ALTER TABLE grid ADD COLUMN note int DEFAULT 10;
ALTER TABLE grid ADD COLUMN price int;
ALTER TABLE grid ALTER COLUMN price SET DEFAULT 9;
ALTER TABLE grid ADD COLUMN qty int DEFAULT 4;
ALTER TABLE grid ALTER COLUMN qty SET NOT NULL;
COMMIT;
ALTER TABLE grid ADD COLUMN code text UNIQUE NOT DEFERRABLE;
SELECT ddlsync.refresh_table('grid');
INSERT INTO grid(id, code) VALUES (2, 'abc')});
progress();
is(target($report), publish($report), 'KEY-07.immediate@schema split migrations and refresh agree');
is(target('SELECT id,note FROM grid ORDER BY id'), "1|10\n2|10",
	'MIX-15.replace@retry the replacement backfills old and new rows');
is(target('SELECT id,price IS NULL,price FROM grid ORDER BY id'), "1|t|\n2|f|9",
	'MIX-15.default@retry setting the default separately affects only new rows');
is(target('SELECT id,qty,code FROM grid ORDER BY id'), "1|4|\n2|4|abc",
	'MIX-15.not-null@retry the backfill satisfies NOT NULL and subsequent writes arrive');
is(target(q{SELECT attnotnull FROM pg_attribute WHERE attrelid='grid'::regclass AND attname='qty'}),
	't', 'MIX-15.not-null@constraint the split migration enforces NOT NULL');
is(target(q{SELECT condeferrable FROM pg_constraint WHERE conrelid='grid'::regclass AND contype='u'}),
	'f', 'KEY-07.immediate@constraint the ordinary inline constraint survives refresh');

$sub->stop;
$pub->stop;
done_testing();
