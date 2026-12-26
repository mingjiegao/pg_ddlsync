# Copyright (c) 2026, PostgreSQL Global Development Group

# Ordering by an object ID inside a domain CHECK can reject a replicated row.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils qw(slurp_file);
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $a = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $b = node('sub');
sub source { return $a->safe_psql('postgres', shift); }
sub target { return $b->safe_psql('postgres', shift); }
subscribe($a, $b, 'sales', undef, 'WITH (disable_on_error=true)');

my $order = q{CONSTRAINT earlier CHECK (VALUE::oid < 'beta'::regclass::oid)};
my $domains = qq{
CREATE DOMAIN ranked AS regclass $order;
CREATE DOMAIN named AS regclass CHECK (VALUE = 'alpha'::regclass)};
source("CREATE TABLE alpha(i int); CREATE TABLE beta(i int); $domains");
target("CREATE TABLE beta(i int); CREATE TABLE alpha(i int); $domains");
my $compare = q{SELECT 'alpha'::regclass::oid < 'beta'::regclass::oid};
is(source($compare) . target($compare), 'tf', 'only the publisher would accept alpha by OID order');

source(q{
CREATE TABLE unsafe_refs(id int PRIMARY KEY, ref ranked);
CREATE TABLE live_refs(id int PRIMARY KEY, ref named);
SELECT ddlsync.register_table('live_refs');
INSERT INTO live_refs VALUES (1,'alpha')});
$a->wait_for_catchup('sales');
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $before = source($events);
for my $case (
	['register', q{SELECT ddlsync.register_table('unsafe_refs')}],
	['alter', 'ALTER TABLE live_refs ADD COLUMN n int, ADD COLUMN refs ranked[]'],
	['index', 'CREATE INDEX by_rank ON live_refs ((ref::ranked))'],
	['check', 'ALTER TABLE live_refs ADD CHECK ((ref::ranked) IS NOT NULL)'],
	['refresh', q{SELECT ddlsync.refresh_table('live_refs')}])
{
	source("ALTER DOMAIN named ADD $order") if $case->[0] eq 'refresh';
	my ($rc, undef, $err) = $a->psql('postgres', "\\set VERBOSITY verbose\n$case->[1]");
	ok($rc && $err =~ /0A000:.*constraint "earlier".*node-local OID/,
		"DEP-06.$case->[0]\@error rejects ordering in the shared domain") or diag($err);
	is(source($events), $before, "DEP-06.$case->[0]\@events");
	source('ALTER DOMAIN named DROP CONSTRAINT earlier') if $case->[0] eq 'refresh';
}
is(source(q{
SELECT NOT EXISTS(SELECT FROM ddlsync.managed_tables WHERE relid='unsafe_refs'::regclass),
       to_regclass('by_rank') IS NULL, count(*) FROM pg_attribute
WHERE attrelid='live_refs'::regclass AND attnum > 0 AND NOT attisdropped}),
	't|t|2', 'no partial registration, index or column remains');
source(q{
ALTER TABLE live_refs ADD COLUMN other named;
SELECT ddlsync.refresh_table('live_refs');
INSERT INTO live_refs VALUES (2,'alpha','alpha')});
$a->wait_for_catchup('sales');
is(target('TABLE live_refs ORDER BY id'), "1|alpha|\n2|alpha|alpha",
	'DEP-06.equal@rows reference equality works through bootstrap, ALTER and refresh');

# Preflight a domain defined differently on B, then repair and retry while
# keeping B's additional, portable table CHECK in place.
my $create = 'CREATE DOMAIN shared_ref AS regclass; CREATE TABLE existing(id int PRIMARY KEY, ref shared_ref)';
source("$create; CREATE TABLE payments(id int PRIMARY KEY); SELECT ddlsync.register_table('payments')");
target("$create; ALTER DOMAIN shared_ref ADD $order");
my $report = "\\set table public.existing\n\\i tools/schema.sql";
isnt(target($report), source($report), 'DEP-06.report@diff identifies the extra domain rule before enrollment');
target('ALTER TABLE existing ADD CONSTRAINT local_ref CHECK ((ref::named) IS NOT NULL)');
$a->wait_for_catchup('sales');
my $offset = -s $b->logfile;
source(q{
BEGIN;
INSERT INTO payments VALUES (1);
SELECT ddlsync.register_table('existing');
INSERT INTO existing VALUES (1,'alpha');
COMMIT});
$b->poll_query_until('postgres', "SELECT NOT subenabled FROM pg_subscription WHERE subname='sales'")
  or die 'subscription still enabled';
like(slurp_file($b->logfile, $offset), qr/check constraint "earlier" depends on a node-local OID/,
	'DEP-06.target@error subscriber rejects the nonportable domain rule');
is(target(q{SELECT count(*) FROM payments; SELECT count(*) FROM ddlsync.managed_tables
WHERE relid='existing'::regclass}), "0\n0", 'DEP-06.target@rollback rejects the local domain before registration commits');
target('ALTER DOMAIN shared_ref DROP CONSTRAINT earlier');
target('ALTER SUBSCRIPTION sales ENABLE');
check_payment($b, 'sales', 1, 'DEP-06.retry@payment');
is(target('TABLE existing'), '1|alpha', 'DEP-06.retry@rows delivers the row once');
is(target(q{SELECT count(*) FROM pg_constraint
WHERE conrelid='existing'::regclass AND conname='local_ref'}), '1',
	'DEP-06.retry@rules retains the extra table CHECK');

# The first unsafe domain can arrive in an ordinary ALTER without an enum
# check event. Only the subscriber has the extra rule on the target type.
my $marker = 1;
for my $case (
	['add', 'ADD COLUMN extra drift_add', "'alpha', 'alpha'"],
	['convert', 'ALTER ref TYPE drift_convert', "'alpha'"],
	['nested', 'ADD COLUMN extra boxes[]',
		q{'alpha', ARRAY[ROW(ARRAY['alpha'::drift_nested])::boxes]}])
{
	my ($key, $ddl, $values) = @$case;
	my $label = "DEP-07.$key";
	my $table = "refs_$key";
	my $domain = "drift_$key";
	my $setup = "CREATE DOMAIN $domain AS regclass";
	$setup .= '; CREATE TYPE boxes AS (refs drift_nested[])' if $key eq 'nested';
	target("$setup; ALTER DOMAIN $domain ADD $order");
	source(qq{
$setup;
CREATE TABLE $table(id int PRIMARY KEY, ref regclass);
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1, NULL)});
	$a->wait_for_catchup('sales');

	my $columns = qq{SELECT attname, atttypid::regtype FROM pg_attribute
WHERE attrelid='$table'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum};
	my $original = source($columns);
	my $start = -s $b->logfile;
	++$marker;
	source("BEGIN; INSERT INTO payments VALUES ($marker); ALTER TABLE $table $ddl; COMMIT");
	my $paid = "SELECT count(*) FROM payments WHERE id=$marker";
	$b->poll_query_until('postgres', qq{
SELECT NOT subenabled OR ($paid) > 0 FROM pg_subscription WHERE subname='sales'})
	  or die "no outcome for $key";
	like(slurp_file($b->logfile, $start), qr/check constraint "earlier" depends on a node-local OID/,
		"$label\@error");
	is(target("$columns; $paid"), "$original\n0", "$label\@unchanged")
	  or BAIL_OUT("subscriber accepted $ddl");
	is(source("$events WHERE table_name='$table' AND op_type='check_enums'"), '0', "$label\@events");

	target("ALTER DOMAIN $domain DROP CONSTRAINT earlier");
	target('ALTER SUBSCRIPTION sales ENABLE');
	check_payment($b, 'sales', $marker, "$label\@retry");
	is(target($columns), source($columns), "$label\@types");
	source("INSERT INTO $table VALUES (2, $values)");
	$a->wait_for_catchup('sales');
	my $rows = "TABLE $table ORDER BY id";
	is(target($rows), source($rows), "$label\@rows");
}

$b->stop;
$a->stop;
done_testing();
