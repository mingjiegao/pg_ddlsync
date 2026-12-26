# Copyright (c) 2026, PostgreSQL Global Development Group

# Ordering by an object ID inside a domain CHECK can reject a replicated row.
use strict;
use warnings FATAL => 'all';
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
		"DEP-06.$case->[0] rejects ordering in the shared domain") or diag($err);
	source('ALTER DOMAIN named DROP CONSTRAINT earlier') if $case->[0] eq 'refresh';
}
is(source($events), $before, 'no rejected change produced an event');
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
	'DEP-06.equal reference equality works through bootstrap, ALTER and refresh');

# Preflight a domain defined differently on B, then repair and retry while
# keeping B's additional, portable table CHECK in place.
my $create = 'CREATE DOMAIN shared_ref AS regclass; CREATE TABLE existing(id int PRIMARY KEY, ref shared_ref)';
source("$create; CREATE TABLE payments(id int PRIMARY KEY); SELECT ddlsync.register_table('payments')");
target("$create; ALTER DOMAIN shared_ref ADD $order");
my $report = "\\set table public.existing\n\\i tools/schema.sql";
isnt(target($report), source($report), 'DEP-06.report identifies the extra domain rule before enrollment');
target('ALTER TABLE existing ADD CONSTRAINT local_ref CHECK ((ref::named) IS NOT NULL)');
$a->wait_for_catchup('sales');
my $offset = -s $b->logfile;
source(q{
BEGIN;
INSERT INTO payments VALUES (1);
SELECT ddlsync.register_table('existing');
INSERT INTO existing VALUES (1,'alpha');
COMMIT});
$b->wait_for_log(qr/check constraint "earlier" depends on a node-local OID/, $offset);
$b->poll_query_until('postgres', "SELECT NOT subenabled FROM pg_subscription WHERE subname='sales'")
  or die 'subscription still enabled';
is(target(q{SELECT count(*) FROM payments; SELECT count(*) FROM ddlsync.managed_tables
WHERE relid='existing'::regclass}), "0\n0", 'DEP-06.target rejects the local domain before registration commits');
target('ALTER DOMAIN shared_ref DROP CONSTRAINT earlier');
target('ALTER SUBSCRIPTION sales ENABLE');
check_payment($b, 'sales', 1);
is(target(q{TABLE existing; SELECT count(*) FROM pg_constraint
WHERE conrelid='existing'::regclass AND conname='local_ref'}), "1|alpha\n1",
	'DEP-06.retry delivers the row once and retains the extra table CHECK');

$b->stop;
$a->stop;
done_testing();
