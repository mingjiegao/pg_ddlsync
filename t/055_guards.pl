# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_ready);

sub rejected
{
	my ($node, $sql, $reason, $label, $case) = @_;
	my ($ret, $out, $err) = $node->psql('postgres', $sql);
	isnt($ret, 0, $case ? "$case\@reject $label" : "$label is rejected");
	like($err, $reason, $case ? "$case\@error" : "$label reports the expected reason");
}

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
for my $node ($pub, $sub)
{
	$node->append_conf('postgresql.conf', 'max_prepared_transactions = 10');
	$node->restart;
	$node->safe_psql('postgres', 'CREATE TABLE payments (id int PRIMARY KEY)');
}
my $conn = $pub->connstr . ' dbname=postgres';
my $attach = 'ALTER SUBSCRIPTION native ADD PUBLICATION p_ddl';
my $two_phase = qr/two_phase = true is not supported/;
$sub->safe_psql('postgres', qq{
CREATE SUBSCRIPTION native CONNECTION '$conn' PUBLICATION p_biz
  WITH (streaming = off, two_phase = true, enabled = false)});
rejected($sub, $attach, $two_phase, 'attaching a pending two-phase subscription');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION native ENABLE');
wait_ready($pub, $sub, 'native');
my $inventory = q{
SELECT subname, subenabled, subslotname, subpublications,
       'p_ddl' = ANY (subpublications) AS has_channel,
       subtwophasestate, substream
FROM pg_subscription
WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY subname};
my $active = 'native|t|native|{p_biz}|f|e|f';
$sub->poll_query_until('postgres', $inventory, $active)
  or die 'waiting for two-phase replication to become active';
$pub->safe_psql('postgres', q{
BEGIN; INSERT INTO payments VALUES (1); PREPARE TRANSACTION 'payment'});
my $prepared = 'SELECT count(*) FROM pg_prepared_xacts WHERE database = current_database()';
$sub->poll_query_until('postgres', $prepared, '1') or die 'payment was not prepared';
rejected($sub, $attach, $two_phase, 'attaching an enabled two-phase subscription',
	'START-06.two-phase-attach');
is($sub->safe_psql('postgres', $inventory), $active, 'START-06.two-phase-attach@unchanged the original stream remains enabled');
is($sub->safe_psql('postgres', $prepared), '1', 'START-06.two-phase-attach@pending the prepared payment remains pending');
$pub->safe_psql('postgres', "COMMIT PREPARED 'payment'");
$pub->wait_for_catchup('native');
is($sub->safe_psql('postgres', 'SELECT id FROM payments'), '1', 'START-06.two-phase-attach@commit the original transaction commits once');

$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION native DISABLE');
$sub->poll_query_until('postgres', 'SELECT count(*) FROM pg_stat_subscription WHERE pid IS NOT NULL', '0')
  or die 'waiting for workers to exit';
$pub->poll_query_until('postgres', "SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'native'")
  or die 'waiting for the native slot to become inactive';
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION native SET (two_phase = false)');
subscribe($pub, $sub, 's', undef, 'WITH (copy_data = false)');
rejected($sub, $attach, qr/only one incoming pg_ddlsync subscription/,
	'attaching a second subscription');
rejected($sub, 'ALTER SUBSCRIPTION s SET (two_phase = true)', $two_phase,
	'enabling two-phase commit after attachment');
is($sub->safe_psql('postgres', $inventory),
	"native|f|native|{p_biz}|f|d|f\ns|t|s|{p_ddl,p_biz}|t|d|f",
	'rejections preserve subscription settings and the inventory identifies the active channel');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION s');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION native ENABLE');
$sub->safe_psql('postgres', $attach);
wait_ready($pub, $sub, 'native');
$pub->poll_query_until('postgres', q{SELECT ddlsync.check_downstream('payments')})
  or die 'waiting for the new sender to include p_ddl';

$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
});
$pub->wait_for_catchup('native');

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
$pub->wait_for_catchup('native');
is($sub->safe_psql('postgres', q{
SELECT relhasrules, EXISTS (SELECT FROM pg_policy WHERE polrelid = c.oid),
       (SELECT qty FROM orders)
FROM pg_class c WHERE c.oid = 'orders'::regclass}), 'f|f|2',
	'only the subsequent column and row replicate');

$sub->stop;
$pub->stop;
done_testing();
