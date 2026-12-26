# Copyright (c) 2026, PostgreSQL Global Development Group

# Every stream carrying a table's data must also carry its DDL events.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $pub = PostgreSQL::Test::Cluster->new('pub');
my $sub = PostgreSQL::Test::Cluster->new('sub');
for my $node ($pub, $sub)
{
	$node->init(allows_streaming => 'logical');
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_ddlsync'");
	$node->append_conf('postgresql.conf', 'track_activity_query_size = 256')
	  if $node == $pub;
	$node->start;
	$node->safe_psql(
		'postgres', q{
CREATE EXTENSION pg_ddlsync;
CREATE TABLE untracked (id int PRIMARY KEY);
CREATE TABLE native_only (id int PRIMARY KEY);
CREATE TABLE mixed (id int PRIMARY KEY);
CREATE TABLE unmatched (id int PRIMARY KEY);
CREATE TABLE orders (id int PRIMARY KEY);
});
}

sub check_rejected
{
	my ($table, $description, $pattern, $case) = @_;
	my ($ret, $stdout, $stderr) =
	  $pub->psql('postgres', "SELECT ddlsync.register_table('$table')");
	isnt($ret, 0, $case ? "$case\@reject $description" : $description);
	like($stderr, $pattern // qr/p_ddl/, $case ? "$case\@error" : 'error explains how to fix coverage');
	is($pub->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM ddlsync.managed_tables),
       (SELECT count(*) FROM ddlsync.ddl_channel)}),
		'0|0', $case ? "$case\@unchanged" : 'rejection leaves the registry and channel untouched');
}

# The comma and p_ddl here are part of one publication name.
$pub->safe_psql(
	'postgres', q{
CREATE PUBLICATION "Sales, p_ddl" FOR TABLE native_only, mixed;
CREATE PUBLICATION "Sales" FOR TABLE orders, untracked;
CREATE PUBLICATION p_unused FOR TABLE unmatched;
});
my $connstr = $pub->connstr . ' dbname=postgres';

# Disable activity reporting on this sender alone. Even a correctly
# configured subscription must fail the check if coverage is unverifiable.
$sub->safe_psql(
	'postgres', qq{
CREATE SUBSCRIPTION sub_hidden CONNECTION '$connstr options=-ctrack_activities=off'
    PUBLICATION "Sales", p_ddl WITH (copy_data = false);
});
$sub->wait_for_subscription_sync($pub, 'sub_hidden');
check_rejected('untracked', 'reject a sender with activity reporting disabled',
	qr/track_activities|track_activity_query_size/);
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sub_hidden');

# A clipped command may show p_ddl but omit some business publications.
my @extra = map { 'long_' . ('x' x 48) . $_ } 1 .. 3;
for my $name (@extra)
{
	$pub->safe_psql('postgres', "CREATE PUBLICATION $name");
}
my $long_list = join(', ', @extra);
$sub->safe_psql(
	'postgres', qq{
CREATE SUBSCRIPTION sub_long CONNECTION '$connstr'
    PUBLICATION p_ddl, $long_list, "Sales" WITH (copy_data = false);
});
$sub->wait_for_subscription_sync($pub, 'sub_long');
check_rejected('untracked', 'reject a clipped replication command',
	qr/track_activity_query_size/);
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sub_long');

$sub->safe_psql(
	'postgres', qq{
CREATE SUBSCRIPTION sub_native CONNECTION '$connstr'
    PUBLICATION "Sales, p_ddl" WITH (copy_data = false);
});
$sub->wait_for_subscription_sync($pub, 'sub_native');
check_rejected('native_only', 'rejects a business-only stream',
	qr/slot "sub_native" streams publication "Sales, p_ddl" without "p_ddl"/, 'JOIN-06.business-only');

# A separate channel subscription cannot order DDL with the native rows.
$sub->safe_psql('postgres',
	"CREATE SUBSCRIPTION sub_ddl CONNECTION '$connstr' PUBLICATION p_ddl");
$sub->wait_for_subscription_sync($pub, 'sub_ddl');
check_rejected('native_only', 'cannot deliver DDL separately',
	qr/slot "sub_native" .* without "p_ddl"/, 'JOIN-06.split-subscriptions');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sub_ddl');

$sub->safe_psql(
	'postgres', qq{
CREATE SUBSCRIPTION sub_covered CONNECTION '$connstr'
    PUBLICATION "Sales, p_ddl", "Sales", p_ddl WITH (copy_data = false);
});
$sub->wait_for_subscription_sync($pub, 'sub_covered');
check_rejected('mixed', 'a covered stream cannot compensate for an uncovered one',
	qr/slot "sub_native" .* without "p_ddl"/);
is($pub->safe_psql('postgres', q{SELECT ddlsync.check_downstream('unmatched')}),
	'f', 'ROUTE-09.unrelated-stream@coverage unrelated streams do not imply coverage');
check_rejected('unmatched', 'reject a table with no matching business stream', undef, 'ROUTE-09.unrelated-stream');

# Only sub_covered carries orders. Its DDL must still reach the subscriber.
$pub->safe_psql(
	'postgres', q{
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD COLUMN amount int;
INSERT INTO orders VALUES (1, 42);
});
$pub->wait_for_catchup('sub_covered');
is($sub->safe_psql('postgres', 'SELECT amount FROM orders WHERE id = 1'),
	'42', 'an unrelated native stream does not block DDL and DML replication');

# Once only the combined subscription remains, enrollment can be retried.
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sub_native');
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('native_only');
ALTER TABLE native_only ADD COLUMN n int;
INSERT INTO native_only VALUES (1, 8)});
$pub->wait_for_catchup('sub_covered');
is($sub->safe_psql('postgres', 'SELECT * FROM native_only'), '1|8',
	'combining both publications restores enrollment and ordered writes');

$sub->stop;
$pub->stop;
done_testing();
