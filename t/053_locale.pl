# Copyright (c) 2026, PostgreSQL Global Development Group

# A dependency name can match while the two databases interpret values differently.
use strict;
use warnings FATAL => 'all';
use Test::More;
use PostgreSQL::Test::Utils qw(check_pg_config);
use t::DDLSync qw(node subscribe check_payment);

my @init = (extra => ['--encoding=UTF8', '--locale=C']);
my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES', @init);
my $sub = node('sub', '', @init);
sub publish { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }

my $us = "ALTER DATABASE postgres SET lc_monetary = 'en_US.UTF-8'";
my $de = "ALTER DATABASE postgres SET lc_monetary = 'de_DE.UTF-8'";
my $money = !$pub->psql('postgres', $us) && !$sub->psql('postgres', $de);
subscribe($pub, $sub, 'regional', undef, 'WITH (disable_on_error = true)');
publish(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
INSERT INTO payments VALUES (0)});
check_payment($sub, 'regional', 0);

subtest 'LOCALE-01.money' => sub {
	plan skip_all => 'requires en_US.UTF-8 and de_DE.UTF-8' unless $money;
	isnt(target('SHOW lc_monetary'), publish('SHOW lc_monetary'), 'different monetary formats');
	publish(q{
CREATE TABLE prices(id int PRIMARY KEY, amount money);
SELECT ddlsync.register_table('prices');
INSERT INTO prices VALUES (1,1234.56::money);
INSERT INTO payments VALUES (1)});
	$sub->poll_query_until('postgres', q{
SELECT NOT subenabled OR EXISTS (SELECT FROM payments WHERE id=1)
FROM pg_subscription WHERE subname='regional'})
	  or die 'timed out waiting for monetary value';
	is(target('SELECT subenabled FROM pg_subscription'), 'f', 'money text blocked apply');
	ok($sub->log_contains(qr/invalid input syntax for type money/), 'apply identifies the invalid money text');
	is(target('SELECT count(*) FROM prices'), 0, 'no misinterpreted amount was committed');
	is(target('SELECT count(*) FROM payments'), 1, 'payment is queued');
	target($us);
	target('ALTER SUBSCRIPTION regional ENABLE');
	check_payment($sub, 'regional', 1);
	publish(q{
ALTER TABLE prices ADD COLUMN fee money DEFAULT '$0.25';
INSERT INTO prices VALUES (2,(-9.87)::money);
INSERT INTO payments VALUES (2)});
	check_payment($sub, 'regional', 2);
	is($_->safe_psql('postgres', 'SELECT id,amount::numeric,fee::numeric FROM prices ORDER BY id'),
		"1|1234.56|0.25\n2|-9.87|0.25", 'historical and new amounts in major currency units')
	  for ($pub, $sub);
};

subtest 'LOCALE-02.collation' => sub {
	plan skip_all => 'requires ICU' unless check_pg_config('#define USE_ICU 1');
	my $rules = "provider=icu,locale='und-u-ks-level2',deterministic=false";
	publish("CREATE COLLATION customer_sort ($rules)");
	target("CREATE COLLATION customer_sort (provider=libc,locale='C')");
	publish(q{
CREATE TABLE labels(id int PRIMARY KEY, name text COLLATE customer_sort UNIQUE);
SELECT ddlsync.register_table('labels');
INSERT INTO labels VALUES (1,'Zebra'),(2,'apple');
INSERT INTO payments VALUES (3)});
	check_payment($sub, 'regional', 3);
	my $report = "\\set table public.labels\n\\i tools/schema.sql";
	isnt(target($report), publish($report), 'comparison reveals different collation providers');
	my $order = "SELECT string_agg(name,',' ORDER BY name) FROM labels";
	my $probe = q{
BEGIN;
WITH added AS (
  INSERT INTO labels VALUES (4,'APPLE') ON CONFLICT DO NOTHING RETURNING id)
SELECT count(*) FROM added;
ROLLBACK};
	is(publish($order), 'apple,Zebra', 'ICU sorts by letters');
	is(target($order), 'Zebra,apple', 'libc C sorts by bytes');
	is(publish($probe), 0, 'ICU rejects the duplicate');
	is(target($probe), 1, 'libc C permits a different case');

	# Quiesce the writer for repair. Simulate an outdated recorded version
	# without requiring a second ICU installation.
	target(qq{
BEGIN;
SET LOCAL pg_ddlsync.allow_subscriber_ddl = on;
ALTER TABLE labels ALTER COLUMN name TYPE text COLLATE "C";
DROP COLLATION customer_sort;
CREATE COLLATION customer_sort ($rules,version='0');
ALTER TABLE labels ALTER COLUMN name TYPE text COLLATE customer_sort;
COMMIT});
	my $current = q{
SELECT collversion=pg_collation_actual_version(oid)
FROM pg_collation WHERE oid='customer_sort'::regcollation};
	is(target($current), 'f', 'recorded and installed ICU versions disagree');
	isnt(target($report), publish($report), 'comparison includes the recorded version');
	target('REINDEX TABLE labels; ALTER COLLATION customer_sort REFRESH VERSION');
	is(target($current), 't', 'version current after rebuilding the index');
	is(target($report), publish($report), 'collation definitions agree after repair');
	publish(q{
ALTER TABLE labels ADD COLUMN active boolean DEFAULT true;
INSERT INTO labels VALUES (3,'banana',false);
INSERT INTO payments VALUES (4)});
	check_payment($sub, 'regional', 4);
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', 'SELECT id,name,active FROM labels ORDER BY name'),
			"2|apple|t\n3|banana|f\n1|Zebra|t", 'matching backfill and ordering on old and new rows');
		is($node->safe_psql('postgres', $probe), 0, 'matching uniqueness after repair');
	}
};

subtest 'LOCALE-03.range' => sub {
	plan skip_all => 'requires ICU' unless check_pg_config('#define USE_ICU 1');
	publish("CREATE COLLATION band_sort (provider=icu,locale='und-u-ks-level2',deterministic=false)");
	target("CREATE COLLATION band_sort (provider=libc,locale='C')");
	for my $node ($pub, $sub)
	{
		$node->safe_psql('postgres', q{
CREATE TYPE band AS RANGE (subtype=text, collation=band_sort, multirange_type_name=bands);
CREATE TYPE exact_band AS RANGE (subtype=text, collation="C")});
	}
	publish(q{
CREATE TABLE intervals(id int PRIMARY KEY, v band,
    hit boolean GENERATED ALWAYS AS (v @> 'B'::text) STORED);
CREATE TABLE grouped(id int PRIMARY KEY, v bands[]);
CREATE TABLE aligned(id int PRIMARY KEY, v exact_band);
SELECT ddlsync.register_table('intervals');
SELECT ddlsync.register_table('grouped');
SELECT ddlsync.register_table('aligned');
INSERT INTO intervals VALUES (1, '[a,z]');
INSERT INTO payments VALUES (5)});
	check_payment($sub, 'regional', 5);
	for my $table (qw(intervals grouped aligned))
	{
		my $report = "\\set table public.$table\n\\i tools/schema.sql";
		my ($a, $b) = (publish($report), target($report));
		if ($table eq 'aligned')
		{
			is($a, $b, 'matching range collations agree');
			next;
		}
		like($a, qr/"range collation", "public\.band_sort"/, "$table names the range collation");
		like($a, qr/collation public\.band_sort.*provider\\": \\"i\\".*recorded/, "$table includes ICU and version");
		isnt($a, $b, "$table exposes the provider mismatch");
	}
	my $value = 'SELECT hit FROM intervals';
	is(publish($value), 't', 'ICU includes B in the range');
	is(target($value), 'f', 'byte ordering excludes B from the same range');
};

$sub->stop;
$pub->stop;
done_testing();
