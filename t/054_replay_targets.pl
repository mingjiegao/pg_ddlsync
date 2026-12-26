# Copyright (c) 2026, PostgreSQL Global Development Group

# Retry one transaction against three different subscriber target states.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 's', 'p_ddl, p_biz', 'WITH (disable_on_error = true)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE marker (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('marker');
});
$pub->wait_for_catchup('s');

# Keep the original OID and READY mapping for the final retry.
my $override = 'SET pg_ddlsync.allow_subscriber_ddl = on;';
$sub->safe_psql('postgres', "$override ALTER TABLE orders RENAME TO saved");
my $offset = -s $sub->logfile;
$pub->safe_psql('postgres', q{
BEGIN;
INSERT INTO marker VALUES (1);
ALTER TABLE orders ADD COLUMN qty int;
INSERT INTO orders VALUES (1, 42);
COMMIT;
});

sub stopped
{
	my ($key, $reason) = @_;
	$sub->poll_query_until('postgres', q{
SELECT NOT subenabled FROM pg_subscription WHERE subname = 's'})
	  or die 'apply did not stop';
	like(slurp_file($sub->logfile, $offset),
		qr/ERROR:  table "public\.orders" \Q$reason\E on subscriber/,
		"REC-19.$key\@error replay stops when orders $reason");
	is($sub->safe_psql('postgres', 'SELECT count(*) FROM marker'), '0',
		"REC-19.$key\@marker earlier DML in the same transaction rolls back");
	is($sub->safe_psql('postgres', q{
SELECT count(*) FROM pg_attribute
WHERE attrelid IN ('saved'::regclass, to_regclass('orders'))
  AND attname = 'qty' AND NOT attisdropped}), '0',
		"REC-19.$key\@schema no column on either target");
	$offset = -s $sub->logfile;
}

stopped('missing', 'does not exist');
$sub->safe_psql('postgres', 'CREATE TABLE orders (id int PRIMARY KEY)');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION s ENABLE');
stopped('unmanaged', 'is not registered in pg_ddlsync');

# Simulate a stale registration without editing PostgreSQL system catalogs.
$sub->safe_psql('postgres',
	q{INSERT INTO ddlsync.managed_tables VALUES ('orders'::regclass)});
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION s ENABLE');
stopped('not-ready', 'is not in READY state');

my $registry = q{SELECT relid::regclass FROM ddlsync.managed_tables
ORDER BY relid::regclass::text};
$sub->safe_psql('postgres', "BEGIN; $override DROP TABLE orders; ROLLBACK");
is($sub->safe_psql('postgres', $registry), "marker\norders\nsaved",
	'REC-19.repair@rollback rolling back a local drop restores the registration');
$sub->safe_psql('postgres', "$override DROP TABLE orders; ALTER TABLE saved RENAME TO orders");
is($sub->safe_psql('postgres', $registry), "marker\norders",
	'REC-19.repair@registry only the dropped relation is pruned');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION s ENABLE');
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', 'SELECT * FROM marker'), '1',
	'REC-19.repair@marker original transaction commits once after repair');
is($sub->safe_psql('postgres', 'SELECT id, qty FROM orders'), '1|42',
	'REC-19.repair@rows queued DDL and subsequent DML reach the original table');

$pub->safe_psql('postgres', 'INSERT INTO orders VALUES (2, 17)');
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', 'SELECT id, qty FROM orders ORDER BY id'),
	"1|42\n2|17", 'REC-19.repair@next later writes reach the repaired target');

# An indirect drop must prune all affected OIDs but leave other schemas alone.
$sub->safe_psql('postgres', 'CREATE SCHEMA archive');
$pub->safe_psql('postgres', q{
CREATE SCHEMA archive;
CREATE TABLE archive.a (id int PRIMARY KEY);
CREATE TABLE archive.b (id int PRIMARY KEY);
SELECT ddlsync.register_table('archive.a');
SELECT ddlsync.register_table('archive.b');
});
$pub->wait_for_catchup('s');
my $drop = 'DROP SCHEMA archive CASCADE';
my ($ret, $out, $err) = $sub->psql('postgres', $drop);
isnt($ret, 0, 'REG-03.cascade@rejected local cascade requires explicit override');
like($err, qr/cannot locally modify replicated pg_ddlsync table "archive\.[ab]"/,
	'REG-03.cascade@error refusal identifies an affected table');
is($sub->safe_psql('postgres', $registry), "archive.a\narchive.b\nmarker\norders",
	'REG-03.cascade@unchanged rejected cascade preserves both registrations');
$sub->safe_psql('postgres', "$override $drop");
is($sub->safe_psql('postgres', $registry), "marker\norders",
	'REG-03.cascade@registry cascade removes both registrations and retains unrelated tables');

$sub->stop;
$pub->stop;
done_testing();
