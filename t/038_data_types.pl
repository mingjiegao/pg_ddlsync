# Copyright (c) 2026, PostgreSQL Global Development Group

# Compare declared types, defaults and actual values across three migration paths.
use strict;
use warnings FATAL => 'all';
use Test::More;
use PostgreSQL::Test::Utils qw(check_pg_config);
use t::DDLSync qw(node subscribe check_payment);

my $types = q{
CREATE TYPE stage AS ENUM ('draft', 'done');
CREATE TYPE point_pair AS (x int, y int);
CREATE DOMAIN price AS numeric(10,2) CHECK (VALUE >= 0);
};
my $pub = node('pub', $types . 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub', $types);
subscribe($pub, $sub, 'types', undef, 'WITH (disable_on_error = true)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');
# Apply the timeout to individual queries across long batches of cases.
$_->set_query_timer_restart() for ($a, $b);
my $marker = 0;

$a->query_safe(q{
CREATE ROLE merchant;
CREATE SCHEMA app AUTHORIZATION merchant;
CREATE TABLE payments (id int PRIMARY KEY);
GRANT INSERT ON payments TO merchant;
SELECT ddlsync.register_table('payments');
SET ROLE merchant});

sub progress
{
	++$marker;
	$a->query_safe("INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'types', $marker);
}

sub rejected
{
	my ($sql, $state, $case) = @_;
	my ($rc, undef, $err) = $pub->psql('postgres',
		"\\set VERBOSITY verbose\nSET ROLE merchant; $sql");
	isnt($rc, 0, 'migration rejected');
	like($err, qr/ERROR:\s+$state:/, "$case\@error expected SQLSTATE $state");
}

# Cast expected literals independently on each node. Compare canonical text
# because types such as json, xml and point lack a regular equality operator.
sub check_values
{
	my ($label, $table, $type, @values) = @_;
	my $cases = join(' ', map {
		"WHEN $_ THEN (($values[$_ - 1])::$type)::text"
	} 1 .. @values);
	my $sql = qq{
SELECT id, pg_typeof(v) = pg_typeof(NULL::$type)
       AND v::text IS NOT DISTINCT FROM CASE id $cases END
FROM $table ORDER BY id};
	my $expected = join("\n", map { "$_|t" } 1 .. @values);
	is($a->query_safe($sql), $expected, "$label-pub $type values");
	is($b->query_safe($sql), $expected, "$label-sub $type values");
}

sub register_table
{
	my ($path, $key, $initial) = @_;
	my $table = lc "app.${path}_$key";
	$table =~ tr/-/_/;
	$a->query_safe(qq{
CREATE TABLE $table (id int PRIMARY KEY$initial);
RESET ROLE;
SELECT ddlsync.register_table('$table');
SET ROLE merchant;
INSERT INTO $table (id) VALUES (1)});
	return $table;
}

sub exercise
{
	my ($path, $key, $type, $first, $other, %cast) = @_;
	plan skip_all => 'XML requires libxml'
	  if $type eq 'xml' && !check_pg_config('#define USE_LIBXML 1');
	my $case = "$path.$key";
	my $column = "v $type DEFAULT $first";
	my $add = $path eq 'TYPE-02' || $path eq 'TYPE-05';
	my $table = register_table($path, $key, $add ? '' : ", $column");
	my @old = ($first);
	if ($cast{target})
	{
		$a->query_safe("INSERT INTO $table VALUES (2, NULL)");
		push @old, 'NULL';
	}
	progress();

	my $definition = qq{
SELECT format_type(atttypid, atttypmod), attndims, attcollation::regcollation, pg_get_expr(adbin, adrelid)
FROM pg_attribute JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = '$table'::regclass AND attname = 'v'};
	if ($add)
	{
		is($b->query_safe("SELECT id FROM $table"), '1', 'row predates the column');
		$a->query_safe("ALTER TABLE $table ADD COLUMN $column");
		progress();
	}
	elsif ($cast{target})
	{
		check_values("$case\@original", $table, $type, @old);
		my $before = $a->query_safe($definition);
		my $alter = "ALTER TABLE $table ALTER COLUMN v TYPE $cast{target}";
		my $changed;
		if ($cast{state})
		{
			rejected($alter, $cast{state}, $case);
		}
		else
		{
			$a->query_safe("BEGIN; $alter");
			$changed = $a->query_safe($definition);
			isnt($changed, $before, "$case\@trial definition changed before rollback");
			$a->query_safe('ROLLBACK');
		}
		progress();
		is($a->query_safe($definition), $before, "$case\@undo-pub original declaration");
		is($b->query_safe($definition), $before, "$case\@undo-sub original declaration");
		if (!$cast{state})
		{
			check_values("$case\@restored", $table, $type, @old);
			$a->query_safe($alter);
			progress();
			is($a->query_safe($definition), $changed, "$case\@commit new declaration");
			$type = $cast{target};
			$old[0] = $first = $cast{converted};
		}
	}
	my $decl = $a->query_safe($definition);
	isnt($decl, '', 'column has a default');
	is($b->query_safe($definition), $decl, "$case\@definition type, modifiers, collation and default match");
	check_values("$case\@history", $table, $type, @old);
	my $id = 1 + @old;
	$a->query_safe("INSERT INTO $table VALUES ($id, DEFAULT), ($id+1, $other), ($id+2, NULL)");
	progress();
	my @values = (@old, $first, $other, 'NULL');
	check_values("$case\@write", $table, $type, @values);
	if ($add)
	{
		$a->query_safe("ALTER TABLE $table ALTER COLUMN v SET DEFAULT $other");
		progress();
		my $changed = $a->query_safe($definition);
		isnt($changed, $decl, 'the default changed');
		is($b->query_safe($definition), $changed, "$case\@replacement new default reached the subscriber");
		$a->query_safe("INSERT INTO $table (id) VALUES (5)");
		progress();
		push @values, $other;
		check_values("$case\@changed", $table, $type, @values);
	}

	# Use the original key after the migration, then delete the newest key.
	my $last = scalar @values;
	$values[0] = $first eq $other ? 'NULL' : $other;
	pop @values;
	$a->query_safe("UPDATE $table SET v = $values[0] WHERE id=1; DELETE FROM $table WHERE id=$last");
	progress();
	check_values("$case\@dml", $table, $type, @values);
}

# Each ordinary type uses both registration and ADD COLUMN with historical rows.
my @general = (
	['bigint', 'bigint', '3000000000', '-4294967297'],
	['bit', 'bit(4)', "B'1010'", "B'0000'"],
	['varbit', 'bit varying(9)', "B'010'", "B'101101'"],
	['boolean', 'boolean', 'false', 'true'],
	['box', 'box', "'(0,1),(3,4)'", "'(4,5),(6,9)'"],
	['bytea', 'bytea', q|'\x00ff'|, q|'\x'|],
	['char', 'char(5)', "'ab'", "'abcde'"],
	['varchar', 'varchar(10)', "'old'", "''"],
	['cidr', 'cidr', "'192.0.2.0/24'", "'2001:db8::/64'"],
	['circle', 'circle', "'<(1,2),3>'", "'<(0,1),5>'"],
	['date', 'date', "'2024-02-29'", "'2026-10-05'"],
	['double', 'double precision', '0.123456789012345', '-9.43'],
	['inet', 'inet', "'2001:db8::1'", "'192.0.2.2'"],
	['integer', 'integer', '2147483647', '-1'],
	['interval', 'interval', "'1 mon 2 days'", "'-3 hours'"],
	['json', 'json', q|'{"ok": true}'|, q|'[1, null]'|],
	['jsonb', 'jsonb', q|'{"a": [null, 1]}'|, q|'null'|],
	['line', 'line', "'{1,-1,0}'", "'{1,1,3}'"],
	['lseg', 'lseg', "'[(1,2),(3,4)]'", "'[(2,3),(5,7)]'"],
	['macaddr', 'macaddr', "'08:00:2b:01:02:03'", "'aa:bb:cc:dd:ee:ff'"],
	['macaddr8', 'macaddr8', "'08:00:2b:01:02:03:04:05'", "'aa:bb:cc:dd:ee:ff:00:11'"],
	['money', 'money', "'12.34'", "'-8.90'"],
	['numeric', 'numeric(10,4)', '12.3456', '-123.45'],
	['path', 'path', "'[(1,2),(3,4)]'", "'((1,1),(2,3),(0,1))'"],
	['lsn', 'pg_lsn', "'0/16B6C50'", "'1/ABC'"],
	['snapshot', 'pg_snapshot', "'10:20:10,13'", "'21:23:22'"],
	['point', 'point', "'(3,4)'", "'(5,6)'"],
	['polygon', 'polygon', "'((0,0),(1,0),(1,1))'", "'((1,1),(2,2),(5,5))'"],
	['real', 'real', '4.125', '-1.25'],
	['smallint', 'smallint', '32767', '-32768'],
	['text', 'text', "'first'", "'test ''ok'' value'"],
	['time', 'time(6)', "'09:59:59.999999'", "'09:58:00'"],
	['timetz', 'timetz(3)', "'23:59:59.999+08'", "'09:50:50.110-03'"],
	['timestamp', 'timestamp(6)', "'2025-01-01 23:59:59.999999'", "'2025-03-06 12:34'"],
	['timestamptz', 'timestamptz(6)', "'2025-01-01 23:59:59.999999+01'", "'2025-03-06 12:34-02'"],
	['tsquery', 'tsquery', "'dog & cat'", "'cat | !rat'"],
	['tsvector', 'tsvector', "'a:1A cat:2,3B'", "'dog:3B,4'"],
	['txid-snapshot', 'txid_snapshot', "'10:20:10,13'", "'21:23:22'"],
	['uuid', 'uuid', "'00000000-0000-4000-8000-000000000001'",
	 "'00000000-0000-4000-8000-000000000002'"],
	['xml', 'xml', "'<x>one</x>'", "'<x>two</x>'"]);

my @types = (@general,
	['internal-char', '"char"', "'Z'", "'Q'"],
	['name', 'name', "'caps'", "'two words'"],
	['oid', 'oid', "'4000'", "'4294967295'"],
	['oid8', 'oid8', "'4294967296'", "'98765'"],
	['tid', 'tid', "'(13,2)'", "'(15,3)'"],
	['xid', 'xid', "'4321'", "'321'"],
	['xid8', 'xid8', "'4294967297'", "'321'"],
	['regclass', 'regclass', "'pg_catalog.pg_class'", "'pg_catalog.pg_type'"],
	['array', 'integer[]', 'ARRAY[1,NULL,3]', "'{}'"],
	['smallint-array', 'smallint[]', "'{-32768,NULL,2}'", "'{32767}'"],
	['name-array', 'name[]', q|'{"one","two words",NULL}'|, "'{two}'"],
	['real-array', 'real[]', "'{{1,2},{3,NULL}}'", "'{NaN}'"],
	['double-array', 'double precision[]', "'[-1:1]={1.25,NULL,-1.5}'", "'{Infinity}'"],
	['char-array', 'char(5)[]', q|'{"xx","3",NULL}'|, "'{zz}'"],
	['varchar-array', 'varchar(6)[]', q|'{"abc","",NULL}'|, "'{xyz}'"],
	['timestamp-array', 'timestamp[]', q|'{"2024-02-29 23:59:59",NULL}'|, "'{infinity}'"],
	['inet-array', 'inet[]', "'{192.0.2.1,NULL}'", "'{2001:db8::1}'"],
	['int8range-array', 'int8range[]', q|'{"[1,9)",empty,NULL}'|, q|'{"[10,20)"}'|],
	['int8multirange-array', 'int8multirange[]', q|'{"{[1,9),[11,13)}",NULL}'|, q|'{"{}"}'|],
	['enum-array', 'stage[]', "'{draft,NULL}'", "'{done}'"],
	['domain-array', 'price[]', "'{10.92,NULL}'", "'{122.43}'"],
	['composite-array', 'point_pair[]', q|'{"(5,7)",NULL}'|, q|'{"(3,1)"}'|],
	['composite', 'point_pair', 'ROW(5,7)::point_pair', 'ROW(3,1)::point_pair'],
	['domain', 'price', '10.92', '1223.43'],
	['enum', 'stage', "'draft'", "'done'"],
	['jsonpath', 'jsonpath', q|'$.items[*].id'|, q|'$.items[0]'|]);

for my $base (qw(int4 int8 num ts tstz date))
{
	my ($one, $two) = $base =~ /^(?:int|num)/
	  ? ('[1,5)', '[7,11)')
	  : ('[2024-01-01,2024-01-04)', '[2025-01-03,2025-01-09)');
	my $key = $base eq 'int4' ? '' : $base;
	push @types,
	  [$key . 'range', $base . 'range', "'$one'", "'$two'"],
	  [$key . 'multirange', $base . 'multirange', "'{$one,$two}'", "'{}'"];
}

for my $spec (@types)
{
	for my $path (qw(TYPE-01 TYPE-02))
	{
		subtest "$path.$spec->[0]" => sub { exercise($path, @$spec) };
	}
}

# Historical rows, new writes and a change of default at type boundaries.
for my $spec (
	['negative-scale', 'numeric(4,-2)', '1250', '-1549'],
	['numeric-special', 'numeric', "'NaN'", "'-Infinity'"],
	['float-special', 'double precision', "'Infinity'", "'NaN'"],
	['date-special', 'date', "'-infinity'", "'infinity'"],
	['timestamp-special', 'timestamp', "'infinity'", "'-infinity'"],
	['dst-fold', 'timestamptz', "'2025-11-02 01:30-04'", "'2025-11-02 01:30 America/New_York'"],
	['dst-gap', 'timestamptz', "'2025-03-09 01:59:59-05'", "'2025-03-09 02:00 America/New_York'"],
	['bounds', 'integer[]', "'[-1:1]={9,NULL,7}'", "'[3:4]={NULL,1}'"],
	['nested', 'integer[]', "'{{1,NULL},{NULL,4}}'", "'{{NULL,NULL},{3,4}}'"],
	['unbounded', 'daterange', "'(,2024-01-01)'", "'[2024-01-01,)'"],
	['empty', 'int4range', "'empty'", "'(,)'"],
	['disjoint', 'int4multirange', "'{(,0),[10,)}'", "'{}'"],
	# Keep ADD defaults small enough for pg_attribute.attmissingval. Store
	# full payloads with explicit writes and a subsequent SET DEFAULT.
	['large-bytea', 'bytea', "decode('ff00','hex')", "decode(repeat('00ff',524288),'hex')"],
	['large-xml', 'xml', "'<empty/>'", "xmlelement(name payload, repeat('x',1048576))"])
{
	subtest "TYPE-05.$spec->[0]" => sub { exercise('TYPE-05', @$spec) };
}

subtest 'TYPE-06.uuidv7' => sub {
	$a->query_safe(q{
CREATE TABLE app.tickets (id uuid PRIMARY KEY DEFAULT uuidv7(), label text);
RESET ROLE;
SELECT ddlsync.register_table('app.tickets');
SET ROLE merchant;
INSERT INTO app.tickets (label) VALUES ('old')});
	progress();
	rejected('ALTER TABLE app.tickets ADD COLUMN token uuid DEFAULT uuidv7()', '0A000', 'TYPE-06.uuidv7');
	$a->query_safe(q{
ALTER TABLE app.tickets ADD COLUMN token uuid;
ALTER TABLE app.tickets ALTER COLUMN token SET DEFAULT uuidv7();
INSERT INTO app.tickets (label) VALUES ('new');
UPDATE app.tickets SET label = 'updated' WHERE label = 'old'});
	progress();
	my $rows = 'SELECT id, label, token FROM app.tickets ORDER BY label';
	my $versions = q{
SELECT label, uuid_extract_version(id), CASE WHEN token IS NULL THEN 0 ELSE uuid_extract_version(token) END
FROM app.tickets ORDER BY label};
	is($a->query_safe($versions), "new|7|7\nupdated|7|0", 'TYPE-06.uuidv7@history old row retains a NULL token');
	is($b->query_safe($rows), $a->query_safe($rows), 'TYPE-06.uuidv7@rows identical generated keys and tokens');
	$a->query_safe("DELETE FROM app.tickets WHERE label = 'updated'");
	progress();
	is($b->query_safe($versions), 'new|7|7', 'TYPE-06.uuidv7@delete delete found the original UUID key');
};

# Serial declarations generate a sequence and NOT NULL rather than a constant.
for my $spec (['smallserial', 'smallint', 32767], ['serial', 'integer', 50000],
	['bigserial', 'bigint', 3000000000])
{
	my ($key, $type, $explicit) = @$spec;
	subtest "TYPE-04.$key" => sub {
		my $table = register_table('TYPE-04', $key, ", v $key");
		progress();
		check_values("TYPE-04.$key\@history", $table, $type, 1);
		rejected("ALTER TABLE $table ADD COLUMN extra $key", '0A000', "TYPE-04.$key");
		$a->query_safe("INSERT INTO $table VALUES (2, DEFAULT), (3, $explicit)");
		progress();
		my $extra = $table . '_extra_seq';
		my $query = qq{
SELECT format_type(atttypid, atttypmod), attnotnull, pg_get_serial_sequence('$table', 'v'),
       to_regclass('$extra') IS NULL
FROM pg_attribute WHERE attrelid='$table'::regclass AND attnum > 1 AND NOT attisdropped};
		is($_->query_safe($query), "$type|t|" . $table . "_v_seq|t",
			'sequence belongs to the original column, no extra column or sequence')
		  for ($a, $b);
		check_values("TYPE-04.$key\@write", $table, $type, 1, 2, $explicit);
	};
}

# Source declaration and default, target, converted default, new input.
for my $spec (
	['varchar', 'varchar(10)', "'old'", 'varchar(64)', "'old'", "repeat('Z',64)"],
	['char', 'char(5)', "'ab'", 'char(12)', "'ab'", "'abcdefghijkl'"],
	['smallint', 'smallint', '32767', 'integer', '32767', '60000'],
	['numeric', 'numeric(10,4)', '12.3456', 'numeric(12,2)', '12.35', '9999999999.99'],
	['timestamp', 'timestamp(6)', "'2025-01-01 23:59:59.999999'",
	 'timestamp(3)', "'2025-01-02 00:00'", "'2025-03-06 12:34:59.231'"],
	['timestamptz', 'timestamptz(6)', "'2025-01-01 23:59:59.999999+01'",
	 'timestamptz(3)', "'2025-01-01 23:00+00'", "'2025-03-06 12:34:59.231-02'"],
	['time', 'time(6)', "'09:59:59.999999'", 'time(0)', "'10:00'", "'12:34'"],
	['real', 'real', '4.125', 'double precision', '4.125', '9.123456789012345'],
	['json', 'json', q|'{"ok": true}'|, 'jsonb', q|'{"ok":true}'|, q|'{"qty":[1,null]}'|],
	['cidr', 'cidr', "'192.0.2.0/24'", 'inet', "'192.0.2.0/24'", "'192.0.2.1/24'"],
	['array', 'integer[]', 'ARRAY[1,NULL,3]', 'bigint[]', 'ARRAY[1,NULL,3]', 'ARRAY[3000000000,4]'],
	['bit', 'bit(4)', "B'1010'", 'bit varying(8)', "B'1010'", "B'10000010'"],
	['to-text', 'varchar(8)', "'hello'", 'text', "'hello'", "'longer than eight'"],
	['from-text', 'text', "'hello'", 'varchar(8)', "'hello'", "'eight888'"],
	['shorten', 'varchar(20)', "'abcd'", 'varchar(4)', "'abcd'", "'xy'"],
	['unpad', 'char(4)', "'ok'", 'varchar(10)', "'ok'", "'abc123'"],
	['integer', 'integer', '2147483647', 'bigint', '2147483647', '3000000000'],
	['bigint', 'bigint', '900000000000', 'numeric(20,2)', '900000000000.00', '999999.99'],
	['scale', 'numeric(12,2)', '54.99', 'numeric(14,4)', '54.9900', '0.0001'],
	['round', 'numeric(10,2)', '-4.50', 'integer', '-5', '3'],
	['double', 'double precision', '12.3456', 'numeric(10,3)', '12.346', '22.891'],
	['date', 'date', "'2024-02-29'", 'timestamp', "'2024-02-29 00:00'", "'2024-03-01 12:13'"],
	['to-date', 'timestamp', "'2024-03-01 23:59:59'", 'date', "'2024-03-01'", "'2024-02-29'"],
	['jsonb', 'jsonb', q|'{"z":2,"x":[1]}'|, 'json', q|'{"x": [1], "z": 2}'|, q|'{"x":null}'|],
	['varbit', 'bit varying(6)', "B'101'", 'bit varying(15)', "B'101'", "B'0010110101'"],
	['inet', 'inet', "'192.0.2.3/24'", 'cidr', "'192.0.2.0/24'", "'198.51.100.0/24'"],
	['macaddr', 'macaddr', "'08:00:2b:01:02:03'", 'macaddr8',
	 "'08:00:2b:ff:fe:01:02:03'", "'08:00:2b:01:02:03:04:05'"],
	['domain', 'numeric(10,2)', '10.02', 'price', '10.02', '5.55'],
	['collate', 'text', "'AbCd'", 'varchar(8) COLLATE "C"', "'AbCd'", "'z'"],
	['array-scale', 'integer[]', "'{1,2,NULL}'", 'numeric(10,2)[]', "'{1.00,2.00,NULL}'", "'{1.23,NULL}'"])
{
	my ($key, $type, $first, $target, $converted, $next) = @$spec;
	subtest "CAST-01.$key" => sub {
		exercise('CAST-01', $key, $type, $first, $next,
			target => $target, converted => $converted);
	};
}

# PostgreSQL rejects overflow and missing assignment casts. pg_ddlsync also
# rejects conversions that depend on the session time zone for old rows.
for my $spec (
	['cidr-length', 'cidr', "'192.0.2.0/24'", 'char(8)', '22001'],
	['inet-length', 'inet', "'192.0.2.3/24'", 'char(8)', '22001'],
	['xml-length', 'xml', "'<x>12</x>'", 'char(8)', '22001'],
	['length', 'varchar(16)', "'long'", 'varchar(3)', '22001'],
	['overflow', 'bigint', '3000000000', 'integer', '22003'],
	['precision', 'numeric(12,2)', '123456.78', 'numeric(5,2)', '22003'],
	['to-zone', 'timestamp', "'2024-03-01 23:59:59'", 'timestamptz', '0A000'],
	['from-zone', 'timestamptz', "'2024-03-01 23:59:59+05'", 'timestamp', '0A000'],
	['range', 'int4range', "'[1,4)'", 'int4multirange', '42804'],
	['uuid', 'text', "'ed74d9e1-658a-4d35-9ad2-c82473f3b05c'", 'uuid', '42804'],
	['integer', 'text', "'42'", 'integer', '42804'])
{
	my ($key, $type, $first, $target, $state) = @$spec;
	subtest "CAST-02.$key" => sub {
		exercise('CAST-02', $key, $type, $first, $first,
			target => $target, state => $state);
	};
}

# Cover every directed assignment or implicit cast between the general-purpose
# types. Use SQL aliases from the same examples as the registration tests.
my $types_sql = join(', ', map { "('$_->[0]', pg_typeof(NULL::$_->[1]))" } @general);
my @casts = split /\n/, $a->query_safe(qq{
WITH types(name, id) AS (VALUES $types_sql)
SELECT s.name, t.name FROM pg_cast c
JOIN types s ON s.id = c.castsource
JOIN types t ON t.id = c.casttarget
WHERE c.castcontext IN ('i', 'a') AND s.id <> t.id
ORDER BY 1, 2});
is(scalar @casts, 77, 'PostgreSQL 19 general-purpose cast directions');

# Pick values representable on both sides, including narrower destinations.
my %sample = map { $_->[0] => [@$_[1..3]] } @general;
$sample{$_}->[1] = 7 for qw(integer bigint);
$sample{char}->[0] = 'char(32)';
$sample{varchar}->[0] = 'varchar(32)';
$sample{varbit}->[1] = "B'1010'";
$sample{macaddr8}->[1] = "'08:00:2b:ff:fe:01:02:03'";
$sample{path}->[1] = "'((1,2),(3,4),(3,1))'";
my %stable = map { $_ => 1 } qw(
	integer-money bigint-money numeric-money money-numeric
	date-timestamptz time-timetz timestamp-timestamptz
	timestamptz-date timestamptz-time timestamptz-timestamp timestamptz-timetz);

for my $edge (@casts)
{
	my ($from, $to) = split /\|/, $edge;
	my $key = "$from-$to";
	my ($type, $first, $other) = @{$sample{$from}};
	my ($target, undef, $next) = @{$sample{$to}};
	my $path = $stable{$key} ? 'CAST-04' : 'CAST-03';
	subtest "$path.$key" => sub {
		exercise($path, $key, $type, $first, $stable{$key} ? $other : $next,
			target => $target, converted => "($first)::$type",
			state => $stable{$key} ? '0A000' : undef);
	};
}

$a->quit;
$b->quit;
$sub->stop;
$pub->stop;
done_testing();
