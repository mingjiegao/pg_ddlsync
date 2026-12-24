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
};
my $pub = node('pub', $tables . q{
CREATE PUBLICATION p_biz FOR TABLE orders;
CREATE PUBLICATION p_reports FOR TABLE reports;
CREATE PUBLICATION p_overlap FOR TABLE reports;
});
my $sub = node('sub', $tables);
subscribe($pub, $sub, 'sub_routes', 'p_ddl, p_biz, p_reports, p_overlap');
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('reports');
});
$pub->wait_for_catchup('sub_routes');

my $managed = q{SELECT relid::regclass FROM ddlsync.managed_tables
ORDER BY relid::regclass::text};
my $state = q{SELECT srsubstate FROM pg_subscription_rel
WHERE srrelid = 'reports'::regclass};
my $change = 'ALTER SUBSCRIPTION sub_routes';
$sub->safe_psql('postgres', "$change DROP PUBLICATION p_overlap");
is($sub->safe_psql('postgres', $managed), "orders\nreports",
	'dropping an overlapping publication preserves both registrations');

for my $action ('DROP PUBLICATION p_reports', 'SET PUBLICATION p_ddl, p_biz')
{
	for my $refresh ('', ' WITH (refresh = false)')
	{
		my ($ret, $stdout, $stderr) =
		  $sub->psql('postgres', "$change $action$refresh");
		isnt($ret, 0, "reject $action$refresh")
		  or BAIL_OUT('the last route was removed');
		like($stderr, $refresh ? qr/refresh/i : qr/reports.*registered|registered.*reports/i,
			'diagnostic identifies the verification problem');
		is($sub->safe_psql('postgres', $state), 'r',
			'the rejected change preserves the READY mapping');
	}
}

$pub->safe_psql('postgres', q{
ALTER TABLE reports ADD COLUMN memo text;
SELECT ddlsync.unregister_table('reports');
INSERT INTO orders VALUES (1);
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', $managed), 'orders',
	'unregistration reaches the subscriber through the retained route');
is($sub->safe_psql('postgres', 'SELECT id FROM orders'), '1',
	'unrelated table continues to replicate');

$sub->safe_psql('postgres', "$change SET PUBLICATION p_ddl, p_biz");
is($sub->safe_psql('postgres', $state), '',
	'a table can be detached after unregistration');
my $stream = q{SELECT query LIKE '%p_reports%'
FROM pg_stat_activity WHERE application_name = 'sub_routes' AND backend_type = 'walsender'};
$pub->poll_query_until('postgres', $stream, 'f')
  or die 'the sender did not detach p_reports';
$sub->safe_psql('postgres', "$change ADD PUBLICATION p_reports WITH (copy_data = false)");
$sub->wait_for_subscription_sync($pub, 'sub_routes');
$pub->poll_query_until('postgres', $stream, 't')
  or die 'the sender did not reattach p_reports';
$pub->safe_psql('postgres', "INSERT INTO reports VALUES (7, 'after reattachment')");
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', 'SELECT id, memo FROM reports'), '7|after reattachment',
	'a new row uses the schema replicated before detachment');

$sub->stop;
$pub->stop;
done_testing();
