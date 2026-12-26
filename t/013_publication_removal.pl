# Copyright (c) 2026, PostgreSQL Global Development Group

# Removing one publication is safe only if the remaining routes cover all
# managed tables. Let PostgreSQL resolve overlapping publication membership.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $tables = q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE reports (id int PRIMARY KEY);
CREATE TABLE archive (id int PRIMARY KEY);
};
my $pub = node('pub', $tables . q{
CREATE PUBLICATION p_biz FOR TABLE orders;
CREATE PUBLICATION p_reports FOR TABLE reports, archive;
CREATE PUBLICATION p_overlap FOR TABLE reports, archive;
});
my $sub = node('sub', $tables);
subscribe($pub, $sub, 'sub_routes', 'p_ddl, p_biz, p_overlap');
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('reports');
ALTER TABLE reports ADD COLUMN memo text;
INSERT INTO reports VALUES (1, 'before');
});
$pub->wait_for_catchup('sub_routes');

my $managed = q{SELECT relid::regclass FROM ddlsync.managed_tables
ORDER BY relid::regclass::text};
my $state = q{SELECT srsubstate FROM pg_subscription_rel
WHERE srrelid = 'reports'::regclass};
my $change = 'ALTER SUBSCRIPTION sub_routes';
sub wait_for_publications
{
	my ($condition) = @_;
	$sub->wait_for_subscription_sync($pub, 'sub_routes');
	$pub->poll_query_until('postgres', qq{
SELECT $condition FROM pg_stat_activity
WHERE application_name = 'sub_routes' AND backend_type = 'walsender'})
	  or die "sender did not switch publications: $condition";
}

$sub->safe_psql('postgres', "$change ADD PUBLICATION p_reports");
wait_for_publications("query LIKE '%p_reports%' AND query LIKE '%p_overlap%'");
$sub->safe_psql('postgres', "$change DROP PUBLICATION p_overlap");
wait_for_publications("query LIKE '%p_reports%' AND query NOT LIKE '%p_overlap%'");
is($sub->safe_psql('postgres', $managed), "orders\nreports",
	'ROUTE-05.subscriber-removal@registry dropping an overlapping publication preserves both registrations');

for my $case (
	['detach-ddl', 'DROP PUBLICATION p_ddl'],
	['drop-last-business', 'DROP PUBLICATION p_reports'],
	['set-without-last-business', 'SET PUBLICATION p_ddl, p_biz'])
{
	for my $refresh ('', ' WITH (refresh = false)')
	{
		my ($name, $action) = @$case;
		my $mode = !$refresh ? '' : $name eq 'detach-ddl' ? '-no-refresh'
		  : $action =~ /^SET/ ? '-set' : '-drop';
		$name = 'remove-without-refresh' if $refresh && $name ne 'detach-ddl';
		my ($ret, $stdout, $stderr) =
		  $sub->psql('postgres', "$change $action$refresh");
		isnt($ret, 0, "ROUTE-06.$name\@rejected$mode reject $action$refresh")
		  or BAIL_OUT('the last route was removed');
		my $diagnostic = $name eq 'detach-ddl' ? qr/cannot detach p_ddl/
		  : $refresh ? qr/refresh/i : qr/reports.*registered|registered.*reports/i;
		like($stderr, $diagnostic, "ROUTE-06.$name\@diagnostic$mode diagnostic identifies the verification problem");
		is($sub->safe_psql('postgres', $state), 'r',
			"ROUTE-06.$name\@ready$mode the rejected change preserves the READY mapping");
	}
}

$pub->safe_psql('postgres', q{
CREATE INDEX memo_idx ON reports(memo);
INSERT INTO reports VALUES (2, 'after');
SELECT ddlsync.register_table('archive');
SELECT ddlsync.unregister_table('archive');
SELECT ddlsync.unregister_table('reports');
INSERT INTO orders VALUES (1);
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', $managed), 'orders',
	'ROUTE-07.direct@registry unregistration reaches the subscriber through the retained route');
is($sub->safe_psql('postgres', 'SELECT id FROM orders'), '1',
	'unrelated table continues to replicate');

is($sub->safe_psql('postgres', q{SELECT to_regclass('memo_idx'), * FROM reports ORDER BY id}),
	"memo_idx|1|before\nmemo_idx|2|after",
	'ROUTE-05.subscriber-removal@rows both old and new rows and the new index survive route edits');

$pub->safe_psql('postgres', q{
COMMENT ON TABLE reports IS 'local';
INSERT INTO reports VALUES (3, 'native');
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', q{
SELECT obj_description('reports'::regclass, 'pg_class'), memo FROM reports WHERE id = 3}),
	'|native', 'ROUTE-07.direct@rows only data follows an unregistered table');

$sub->safe_psql('postgres', "$change SET PUBLICATION p_ddl, p_biz");
wait_for_publications("query NOT LIKE '%p_reports%'");
is($sub->safe_psql('postgres', $state), '',
	'ROUTE-07.direct@detached a table can be detached after unregistration');

my $baseline = q{
SELECT table_name, column_name, data_type FROM information_schema.columns
WHERE table_schema = 'public' AND table_name IN ('reports', 'archive')
ORDER BY table_name, ordinal_position;
SELECT * FROM reports ORDER BY id;
SELECT * FROM archive ORDER BY id};
is($sub->safe_psql('postgres', $baseline), $pub->safe_psql('postgres', $baseline),
	'ROUTE-08.previously-populated@baseline verify matching columns and rows before skipping the initial copy');
$sub->safe_psql('postgres', "$change ADD PUBLICATION p_reports WITH (copy_data = false)");
wait_for_publications("query LIKE '%p_reports%'");
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('reports');
SELECT ddlsync.register_table('archive');
ALTER TABLE reports ADD COLUMN reopened int DEFAULT 10;
ALTER TABLE archive ADD COLUMN memo text;
INSERT INTO reports VALUES (4, 'again', 50);
INSERT INTO archive VALUES (1, 'first');
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', 'SELECT * FROM reports ORDER BY id'),
	"1|before|10\n2|after|10\n3|native|10\n4|again|50",
	'ROUTE-08.previously-populated@rows no duplicate copy and migration applies to old and new rows');
is($sub->safe_psql('postgres', 'SELECT * FROM archive'), '1|first',
	'ROUTE-08.previously-empty@rows subsequent DDL and the first insert both arrive');

$sub->stop;
$pub->stop;
done_testing();
