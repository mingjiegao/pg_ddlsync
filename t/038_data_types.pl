# Copyright (c) 2026, PostgreSQL Global Development Group

# Compare declared types, defaults and actual values across three migration paths.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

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
my $marker = 0;

$a->query_safe(q{
CREATE ROLE merchant;
CREATE SCHEMA app AUTHORIZATION merchant;
CREATE TABLE payments (id int PRIMARY KEY);
GRANT INSERT ON payments TO merchant;
SELECT ddlsync.register_table('payments');
SET ROLE merchant});

sub advance
{
	++$marker;
	$a->query_safe("INSERT INTO payments VALUES ($marker)");
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR EXISTS (SELECT FROM payments WHERE id = $marker)
FROM pg_subscription WHERE subname = 'types'})
	  or die "timed out waiting for payment $marker";
	is($b->query_safe("SELECT count(*) FROM payments WHERE id = $marker"), '1',
		"payment $marker arrived once") or BAIL_OUT('type migration blocked replay');
}

# Cast expected literals independently on each node. JSON has no equality
# operator, so compare the original JSON text, including its whitespace.
sub check_values
{
	my ($table, $type, @values) = @_;
	my $cast = $type eq 'json' ? '::text' : '';
	my $cases = join(' ', map {
		"WHEN $_ THEN ($values[$_ - 1])::$type$cast"
	} 1 .. @values);
	my $sql = "SELECT id, v$cast IS NOT DISTINCT FROM CASE id $cases END FROM $table ORDER BY id";
	my $expected = join("\n", map { "$_|t" } 1 .. @values);
	is($a->query_safe($sql), $expected, "publisher $type values");
	is($b->query_safe($sql), $expected, "subscriber $type values");
}

sub exercise
{
	my ($path, $key, $type, $first, $other, $target, $converted, $next) = @_;
	my $table = lc "app.${path}_$key";
	$table =~ tr/-/_/;
	my $column = "v $type DEFAULT $first";
	my $initial = $path eq 'TYPE-02' ? '' : ", $column";
	$a->query_safe(qq{
CREATE TABLE $table (id int PRIMARY KEY$initial);
RESET ROLE;
SELECT ddlsync.register_table('$table');
SET ROLE merchant;
INSERT INTO $table (id) VALUES (1)});
	advance();

	my $definition = qq{
SELECT format_type(atttypid, atttypmod), pg_get_expr(adbin, adrelid)
FROM pg_attribute JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = '$table'::regclass AND attname = 'v'};
	if ($path eq 'TYPE-02')
	{
		is($b->query_safe("SELECT id FROM $table"), '1', 'row predates the column');
		$a->query_safe("ALTER TABLE $table ADD COLUMN $column");
		advance();
	}
	elsif ($path eq 'CAST-01')
	{
		check_values($table, $type, $first);
		my $before = $a->query_safe($definition);
		my $alter = "ALTER TABLE $table ALTER COLUMN v TYPE $target";
		$a->query_safe("BEGIN; $alter");
		isnt($a->query_safe($definition), $before, 'definition changed before rollback');
		$a->query_safe('ROLLBACK');
		advance();
		is($_->query_safe($definition), $before, 'rollback preserved the original declaration')
		  for ($a, $b);
		check_values($table, $type, $first);
		$a->query_safe($alter);
		advance();
		($type, $first, $other) = ($target, $converted, $next);
	}
	my $decl = $a->query_safe($definition);
	isnt($decl, '', 'column has a default');
	is($b->query_safe($definition), $decl, 'type, modifiers and default match');
	check_values($table, $type, $first);
	$a->query_safe("INSERT INTO $table VALUES (2, DEFAULT), (3, $other), (4, NULL)");
	advance();
	check_values($table, $type, $first, $first, $other, 'NULL');
	if ($path eq 'TYPE-02')
	{
		$a->query_safe("ALTER TABLE $table ALTER COLUMN v SET DEFAULT $other");
		advance();
		my $changed = $a->query_safe($definition);
		isnt($changed, $decl, 'the default changed');
		is($b->query_safe($definition), $changed, 'new default reached the subscriber');
		$a->query_safe("INSERT INTO $table (id) VALUES (5)");
		advance();
		check_values($table, $type, $first, $first, $other, 'NULL', $other);
	}
}

# Source declaration, default and explicit value. Each conversion also
# specifies the target, independently expected old value and a new input.
for my $spec (
	['varchar', 'varchar(10)', "'old'", "''",
	 'varchar(64)', "'old'", "repeat('Z',64)"],
	['char', 'char(5)', "'ab'", "'abcde'",
	 'char(12)', "'ab'", "'abcdefghijkl'"],
	['smallint', 'smallint', '32767', '-32768', 'integer', '32767', '60000'],
	['numeric', 'numeric(10,4)', '12.3456', '-123.45',
	 'numeric(12,2)', '12.35', '9999999999.99'],
	['timestamp', 'timestamp(6)', "'2025-01-01 23:59:59.999999'", "'2025-03-06 12:34'",
	 'timestamp(3)', "'2025-01-02 00:00'", "'2025-03-06 12:34:59.231'"],
	['timestamptz', 'timestamptz(6)', "'2025-01-01 23:59:59.999999+01'", "'2025-03-06 12:34-02'",
	 'timestamptz(3)', "'2025-01-01 23:00+00'", "'2025-03-06 12:34:59.231-02'"],
	['time', 'time(6)', "'09:59:59.999999'", "'09:58:00'", 'time(0)', "'10:00'", "'12:34'"],
	['real', 'real', '4.125', '-1.25', 'double precision', '4.125', '9.123456789012345'],
	['json', 'json', q|'{"ok": true}'|, q|'[1, null]'|,
	 'jsonb', q|'{"ok":true}'|, q|'{"qty":[1,null]}'|],
	['cidr', 'cidr', "'192.0.2.0/24'", "'192.0.2.128/25'",
	 'inet', "'192.0.2.0/24'", "'192.0.2.1/24'"],
	['array', 'integer[]', 'ARRAY[1,NULL,3]', "'{}'",
	 'bigint[]', 'ARRAY[1,NULL,3]', 'ARRAY[3000000000,4]'],
	['bit', 'bit(4)', "B'1010'", "B'0000'", 'bit varying(8)', "B'1010'", "B'10000010'"],
	['inet', 'inet', "'2001:db8::1'", "'192.0.2.2'"],
	['range', 'int4range', "'[1,5)'", "'(2,10]'"],
	['multirange', 'int4multirange', "'{[1,3),[5,7)}'", "'{}'"],
	['composite', 'point_pair', 'ROW(5,7)::point_pair', 'ROW(3,1)::point_pair'],
	['domain', 'price', '10.92', '1223.43'],
	['enum', 'stage', "'draft'", "'done'"],
	['boolean', 'boolean', 'false', 'true'],
	['uuid', 'uuid', "'00000000-0000-4000-8000-000000000001'",
	 "'00000000-0000-4000-8000-000000000002'"],
	['jsonb', 'jsonb', q|'{"a": [null, 1]}'|, q|'null'|],
	['bytea', 'bytea', q|'\x00ff'|, q|'\x'|],
	['interval', 'interval', "'1 mon 2 days'", "'-3 hours'"])
{
	for my $path ('TYPE-01', 'TYPE-02', 'CAST-01')
	{
		next if $path eq 'CAST-01' && !defined $spec->[4];
		subtest "$path.$spec->[0]" => sub { exercise($path, @$spec) };
	}
}
$a->quit;
$b->quit;
$sub->stop;
$pub->stop;
done_testing();
