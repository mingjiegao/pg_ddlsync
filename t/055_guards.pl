# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

sub rejected
{
	my ($node, $sql, $reason, $label) = @_;
	my ($ret, $out, $err) = $node->psql('postgres', $sql);
	isnt($ret, 0, "$label is rejected");
	like($err, $reason, "$label reports the expected reason");
}

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $conn = $pub->connstr . ' dbname=postgres';
my $attach = 'ALTER SUBSCRIPTION native ADD PUBLICATION p_ddl';
my $two_phase = qr/two_phase = true is not supported/;
$sub->safe_psql('postgres', qq{
CREATE SUBSCRIPTION native CONNECTION '$conn' PUBLICATION p_biz
  WITH (streaming = off, two_phase = true, enabled = false)});
rejected($sub, $attach, $two_phase, 'attaching a two-phase subscription');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION native SET (two_phase = false)');
subscribe($pub, $sub, 's');
rejected($sub, $attach, qr/only one incoming pg_ddlsync subscription/,
	'attaching a second subscription');
rejected($sub, 'ALTER SUBSCRIPTION s SET (two_phase = true)', $two_phase,
	'enabling two-phase commit after attachment');
is($sub->safe_psql('postgres', q{
SELECT subname, subpublications, subtwophasestate FROM pg_subscription ORDER BY subname}),
	"native|{p_biz}|d\ns|{p_ddl,p_biz}|d", 'rejections preserve subscription settings');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION native');

$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
});
$pub->wait_for_catchup('s');

my $events = 'SELECT * FROM ddlsync.ddl_channel ORDER BY event_id';
my $before = $pub->safe_psql('postgres', $events);
isnt($before, '', 'registration provides a channel row to update');
rejected($pub, "UPDATE ddlsync.ddl_channel SET table_name = 'changed'",
	qr/UPDATE is not supported on ddlsync.ddl_channel/, 'channel UPDATE');
rejected($pub, q{COPY ddlsync.ddl_channel FROM STDIN WITH (FORMAT csv);
1,node,00000000-0000-0000-0000-000000000001,ddl,public,orders,{p_biz},test,2025-01-01
\.
}, qr/COPY into ddlsync.ddl_channel is not supported/, 'channel COPY');
# Without an index PostgreSQL routes ON CONFLICT through ordinary insert.
rejected($pub, q{
INSERT INTO ddlsync.ddl_channel SELECT * FROM ddlsync.ddl_channel
ON CONFLICT DO NOTHING},
	qr/accepts only incremental logical replication inserts/, 'channel ON CONFLICT');
is($pub->safe_psql('postgres', $events), $before, 'channel contents are unchanged');

my $rule = 'CREATE RULE keep AS ON DELETE TO orders DO INSTEAD NOTHING';
my $policy = 'CREATE POLICY visible ON orders USING (true)';
my $local = qr/cannot locally modify replicated pg_ddlsync table "public.orders"/;
rejected($sub, $rule, $local, 'subscriber rule');
rejected($sub, $policy, $local, 'subscriber policy');
$pub->safe_psql('postgres', "$rule; $policy");
is($pub->safe_psql('postgres', $events), $before, 'publisher rule and policy emit no DDL');
$pub->safe_psql('postgres', 'ALTER TABLE orders ADD COLUMN qty int; INSERT INTO orders VALUES (1, 2)');
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', q{
SELECT relhasrules, EXISTS (SELECT FROM pg_policy WHERE polrelid = c.oid),
       (SELECT qty FROM orders)
FROM pg_class c WHERE c.oid = 'orders'::regclass}), 'f|f|2',
	'only the subsequent column and row replicate');

$sub->stop;
$pub->stop;
done_testing();
