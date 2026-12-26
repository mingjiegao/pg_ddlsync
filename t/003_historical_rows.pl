# Copyright (c) 2026, PostgreSQL Global Development Group

# DDL that rewrites existing rows must give the same result on both nodes.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

sub init_ddlsync_node
{
	my ($name, $timezone) = @_;
	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->init(allows_streaming => 'logical');
	$node->append_conf(
		'postgresql.conf', qq(
shared_preload_libraries = 'pg_ddlsync'
timezone = '$timezone'
));
	$node->start;
	$node->safe_psql(
		'postgres', q{
CREATE EXTENSION pg_ddlsync;
CREATE DOMAIN public.event_time AS timestamptz DEFAULT now();
});
	return $node;
}

my $pub = init_ddlsync_node('pub', 'Asia/Shanghai');
my $sub = init_ddlsync_node('sub', 'UTC');
isnt($pub->safe_psql('postgres', 'SHOW TimeZone'),
	$sub->safe_psql('postgres', 'SHOW TimeZone'),
	'publisher and subscriber use different time zones');
my $connstr = $pub->connstr . ' dbname=postgres';
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
$sub->safe_psql('postgres',
	"CREATE SUBSCRIPTION sub_rows CONNECTION '$connstr' PUBLICATION p_ddl, p_biz");
$sub->wait_for_subscription_sync($pub, 'sub_rows');

# An empty table has no rows to backfill. Subsequent DML carries the timestamp.
$pub->safe_psql(
	'postgres', q{
CREATE TABLE events (id int PRIMARY KEY, day date, amount int);
SELECT ddlsync.register_table('events');
ALTER TABLE events ADD COLUMN created_at timestamptz NOT NULL DEFAULT now();
INSERT INTO events VALUES (1, '2025-01-01', 42);
});
$pub->wait_for_catchup('sub_rows');
my $row = q{SELECT id, day, amount, extract(epoch FROM created_at) FROM events};
is($sub->safe_psql('postgres', $row), $pub->safe_psql('postgres', $row),
	'the default on an empty table is evaluated once for the new row');

my $columns = q{
SELECT attname, format_type(atttypid, atttypmod), attnotnull,
       pg_get_expr(adbin, adrelid)
FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = 'events'::regclass AND attnum > 0 AND NOT attisdropped
ORDER BY attnum};
my $channel_count = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $before = $pub->safe_psql('postgres', $channel_count);
my $original_columns = $pub->safe_psql('postgres', $columns);
my $original_row = $pub->safe_psql('postgres', $row);
my %risk = (
	'ADD COLUMN inherited_stamp public.event_time' => 'MIX-09.domain-default-now',
	'ALTER COLUMN day TYPE timestamptz' => 'MIX-09.date-to-timestamptz');
for my $change (
	'ADD COLUMN stamp timestamptz DEFAULT now()',
	'ADD COLUMN inherited_stamp public.event_time',
	'ALTER COLUMN day TYPE timestamptz',
	'ALTER COLUMN created_at TYPE text',
	'ADD COLUMN extra int DEFAULT 1, ADD COLUMN unsafe float8 DEFAULT random()')
{
	my ($ret, $stdout, $stderr) =
	  $pub->psql('postgres', "ALTER TABLE events $change");
	isnt($ret, 0, "reject $change on a populated table");
	my $label = $risk{$change};
	like($stderr, qr/pg_ddlsync.*non-empty/i, $label ? "$label\@error" : 'report the historical row risk');
	if ($label)
	{
		is($pub->safe_psql('postgres', $row), $original_row, "$label\@rows");
		is($pub->safe_psql('postgres', $columns), $original_columns, "$label\@columns");
	}
}
is($pub->safe_psql('postgres', $channel_count), $before,
	'rejected statements leave no channel events');

is($pub->safe_psql('postgres', $columns), $original_columns,
	'rejection rolls back the entire ALTER TABLE including the safe subcommand');

$pub->safe_psql(
	'postgres', q{
ALTER TABLE events ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now();
ALTER TABLE events ADD COLUMN updated_at public.event_time DEFAULT NULL;
ALTER TABLE events ALTER COLUMN updated_at SET DEFAULT now();
ALTER TABLE events ADD COLUMN fee int DEFAULT 7, ALTER COLUMN amount TYPE bigint;
});
$pub->wait_for_catchup('sub_rows');
is($sub->safe_psql('postgres', $columns), $pub->safe_psql('postgres', $columns),
	'deterministic backfill and type widening preserve the schema');
is($sub->safe_psql('postgres',
	'SELECT amount, pg_typeof(amount), fee, updated_at IS NULL FROM events'),
	'42|bigint|7|t', 'an explicit NULL overrides the domain default for old rows');
my $rewritten_row =
  q{SET TIME ZONE 'UTC'; SELECT * FROM events ORDER BY id};
is($sub->safe_psql('postgres', $rewritten_row),
	$pub->safe_psql('postgres', $rewritten_row),
	'historical row values match after widening');

# A local object identifier need not have the same value on another node.
$sub->safe_psql('postgres', 'CREATE TABLE local_only(id int)');
$_->safe_psql('postgres', 'CREATE DOMAIN local_number AS oid') for ($pub, $sub);
$pub->safe_psql('postgres', q{
CREATE TABLE bad_source(id int, ok bool GENERATED ALWAYS AS (tableoid <> 0) STORED);
CREATE TABLE refs(id int PRIMARY KEY, src regclass, mirror regclass GENERATED ALWAYS AS (src) STORED,
    ok bool GENERATED ALWAYS AS (id > 0) STORED);
SELECT ddlsync.register_table('refs');
ALTER TABLE refs ADD COLUMN ref regclass DEFAULT 'refs';
INSERT INTO refs (id,src) VALUES (1,'refs')});
$pub->wait_for_catchup('sub_rows');
my $oid = q{SELECT 'refs'::regclass::oid};
isnt($pub->safe_psql('postgres', $oid), $sub->safe_psql('postgres', $oid),
	'the same name has distinct local identifiers');
$before = $pub->safe_psql('postgres', $channel_count);
for my $case (
	['register', "SELECT ddlsync.register_table('bad_source')"],
	['add', 'ALTER TABLE refs ADD COLUMN seen bool GENERATED ALWAYS AS (tableoid <> 0) STORED'],
	['replace', 'ALTER TABLE refs ALTER ok SET EXPRESSION AS (tableoid <> 0)'],
	['generated', 'ALTER TABLE refs ADD COLUMN n int GENERATED ALWAYS AS (src::int) STORED'],
	['backfill', q{ALTER TABLE refs ADD COLUMN qty int, ADD COLUMN n bigint DEFAULT 'refs'::regclass::bigint}],
	['numeric', q{ALTER TABLE refs ADD COLUMN n oid DEFAULT 'refs'::regclass}],
	['nested', q{ALTER TABLE refs ADD COLUMN n int DEFAULT 1 + 'refs'::regclass::int}],
	['least', 'ALTER TABLE refs ADD COLUMN n regclass GENERATED ALWAYS AS (least(src,ref)) STORED'],
	['arrays', 'ALTER TABLE refs ADD COLUMN n bool GENERATED ALWAYS AS (ARRAY[src] < ARRAY[ref]) STORED'],
	['sort', 'ALTER TABLE refs ADD COLUMN ordered regclass[] GENERATED ALWAYS AS (array_sort(ARRAY[src,ref])) STORED'],
	['compare', 'ALTER TABLE refs ADD COLUMN cmp int GENERATED ALWAYS AS (btarraycmp(ARRAY[src],ARRAY[ref])) STORED'],
	['nullif-oid', 'ALTER TABLE refs ADD COLUMN n oid GENERATED ALWAYS AS (NULLIF(src,ref)) STORED'],
	['mixed', q{ALTER TABLE refs ADD COLUMN n bool GENERATED ALWAYS AS
	    (src IN ('refs'::regclass, 42::oid)) STORED}],
	['distinct-oid', q{ALTER TABLE refs ADD COLUMN is_local bool GENERATED ALWAYS AS
	    (src::oid IS DISTINCT FROM 42::oid) STORED}],
	['domain', q{ALTER TABLE refs ADD COLUMN n local_number DEFAULT 'refs'::regclass}],
	['stored', 'ALTER TABLE refs ALTER mirror TYPE bigint'],
	['convert', 'ALTER TABLE refs ALTER ref TYPE bigint'])
{
	my ($key, $sql) = @$case;
	my ($rc, undef, $err) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /0A000:.*node-local.*OID/, "VALUE-01.$key\@error identifies a nonportable expression")
	  or diag($err);
	is($pub->safe_psql('postgres', $channel_count), $before, "VALUE-01.$key\@events");
}
is($pub->safe_psql('postgres', q{SELECT count(*) FROM ddlsync.managed_tables
WHERE relid='bad_source'::regclass}), '0', 'VALUE-01.register@registry failed registration leaves no entry');
$pub->safe_psql('postgres', q{
ALTER TABLE refs ADD COLUMN qty int DEFAULT 3;
ALTER TABLE refs ADD COLUMN same_ref bool GENERATED ALWAYS AS (src = 'refs'::regclass) STORED;
ALTER TABLE refs ALTER ok SET EXPRESSION AS (id > 1);
INSERT INTO refs (id,src) VALUES (2,'pg_class')});
$pub->wait_for_catchup('sub_rows');
for my $node ($pub, $sub)
{
	is($node->safe_psql('postgres', 'SELECT * FROM refs ORDER BY id'),
		"1|refs|refs|f|refs|3|t\n2|pg_class|pg_class|t|refs|3|f",
		'VALUE-01.portable@' . $node->name . ' object names and generated values');
}

$pub->safe_psql('postgres', q{
ALTER TABLE refs
    ADD COLUMN differs bool GENERATED ALWAYS AS (src IS DISTINCT FROM ref) STORED,
    ADD COLUMN matches bool GENERATED ALWAYS AS (src IS NOT DISTINCT FROM 'refs'::regclass) STORED;
INSERT INTO refs(id,src) VALUES (3,NULL)});
$pub->wait_for_catchup('sub_rows');
for my $node ($pub, $sub)
{
	is($node->safe_psql('postgres', 'SELECT id,differs,matches FROM refs ORDER BY id'),
		"1|f|t\n2|t|f\n3|t|f", 'VALUE-01.null-safe@' . $node->name . ' reference comparisons');
}

# The same pair of relation names sorts in opposite OID order.
$pub->safe_psql('postgres', 'CREATE TABLE alpha(i int); CREATE TABLE beta(i int)');
$sub->safe_psql('postgres', 'CREATE TABLE beta(i int); CREATE TABLE alpha(i int)');
my $ordered = q{SELECT 'alpha'::regclass::oid < 'beta'::regclass::oid};
isnt($pub->safe_psql('postgres', $ordered), $sub->safe_psql('postgres', $ordered),
	'the local object ordering differs');
$pub->safe_psql('postgres', q{
CREATE TABLE edges(id int PRIMARY KEY, a regclass, b regclass, tag int,
    allowed bool GENERATED ALWAYS AS (a IN ('alpha'::regclass,'beta'::regclass)) STORED,
    CONSTRAINT different CHECK (NULLIF(a,b) IS NOT NULL),
    CONSTRAINT permitted CHECK (b IN ('alpha'::regclass,'beta'::regclass)));
CREATE UNIQUE INDEX by_tag ON edges(tag) WHERE a::oid > b::oid;
CREATE TABLE sorted(a regclass, b regclass, CHECK (a::oid < b::oid));
CREATE TABLE ranked(a regclass, b regclass, lo regclass GENERATED ALWAYS AS (least(a,b)) STORED)});
$before = $pub->safe_psql('postgres', $channel_count);
for my $case (['index', 'edges'], ['constraint', 'sorted'], ['rank', 'ranked'])
{
	my ($key, $table) = @$case;
	my ($rc, undef, $err) = $pub->psql('postgres', "SELECT ddlsync.register_table('$table')");
	ok($rc && $err =~ /node-local OID/, "VALUE-02.$key\@error rejects the existing definition")
	  or BAIL_OUT("unexpected registration result for $table: $err");
	is($pub->safe_psql('postgres', qq{SELECT count(*) FROM ddlsync.managed_tables
WHERE relid='$table'::regclass}), '0', "VALUE-02.$key\@registry");
	is($pub->safe_psql('postgres', $channel_count), $before, "VALUE-02.$key\@events");
}
$pub->safe_psql('postgres', q{
DROP INDEX by_tag;
SELECT ddlsync.register_table('edges');
INSERT INTO edges VALUES (1,'alpha','beta',7)});
$before = $pub->safe_psql('postgres', $channel_count);
for my $case (
	['predicate', 'CREATE UNIQUE INDEX by_tag ON edges(tag) WHERE a::oid > b::oid'],
	['expression', q{CREATE INDEX by_tag ON edges((tag + 'alpha'::regclass::bigint))}],
	['greatest', 'CREATE INDEX by_tag ON edges((greatest(a,b)))'],
	['arrays', 'CREATE INDEX by_tag ON edges(tag) WHERE ARRAY[a] >= ARRAY[b]'],
	['nested', 'ALTER TABLE edges ADD CONSTRAINT ordered CHECK (a = least(a,b))'],
	['mixed', q{CREATE INDEX by_tag ON edges(tag) WHERE a = ANY(ARRAY[42::oid, b::oid])}],
	['numbers', q{ALTER TABLE edges ADD CHECK (a = ANY('{1,2}'::oid[])) NOT VALID}],
	['check', 'ALTER TABLE edges ADD CONSTRAINT ordered CHECK (a::oid < b::oid)'])
{
	my ($key, $sql) = @$case;
	my ($rc, undef, $err) = $pub->psql('postgres', $sql);
	ok($rc && $err =~ /node-local OID/, "VALUE-02.$key\@error rejects node-local OIDs") or diag($err);
	is($pub->safe_psql('postgres', $channel_count), $before, "VALUE-02.$key\@events");
}
$pub->safe_psql('postgres', q{
CREATE UNIQUE INDEX by_tag ON edges(tag) WHERE a = b;
ALTER TABLE edges ADD CONSTRAINT ordered CHECK (a <> b);
CREATE INDEX allowed_edge ON edges(tag) WHERE a = ANY(ARRAY['alpha'::regclass,b]);
SELECT ddlsync.refresh_table('edges');
INSERT INTO edges VALUES (2,'alpha','beta',7),(3,'pg_class','beta',8)});
$pub->wait_for_catchup('sub_rows');
is($sub->safe_psql('postgres', 'SELECT * FROM edges ORDER BY id'),
	"1|alpha|beta|7|t\n2|alpha|beta|7|t\n3|pg_class|beta|8|f", 'VALUE-02.portable@rows equality uses local references');
is($sub->safe_psql('postgres', q{SELECT to_regclass('allowed_edge') IS NOT NULL}),
	't', 'VALUE-02.membership@index IN, ANY and NULLIF null tests survive refresh');

for my $case (['permitted', 'alpha', 'pg_class'], ['different', 'beta', 'beta'])
{
	my ($name, $a, $b) = @$case;
	my ($rc, undef, $err) = $pub->psql('postgres', "INSERT INTO edges VALUES (4,'$a','$b',9)");
	ok($rc && $err =~ /check constraint "$name"/, "VALUE-02.membership\@$name enforces $name") or diag($err);
}

$sub->stop;
$pub->stop;
done_testing();
