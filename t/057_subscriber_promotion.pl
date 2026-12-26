# Copyright (c) 2026, PostgreSQL Global Development Group

# Hand a paused subscription to a physical standby without copying rows again.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$sub->backup('base');
$standby->init_from_backup($sub, 'base', has_streaming => 1);
$standby->start;
subscribe($pub, $sub, 'sales');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1)});
$pub->wait_for_catchup('sales');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
$sub->poll_query_until('postgres', q{
SELECT NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subname = 'sales' AND pid IS NOT NULL)})
  or die 'old subscription workers still running';
$pub->poll_query_until('postgres',
	q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'})
  or die 'old subscriber still connected';
my $origin = q{SELECT remote_lsn FROM pg_replication_origin_status o
JOIN pg_subscription s ON o.external_id = 'pg_' || s.oid::text
WHERE s.subname = 'sales'};
my $position = $sub->safe_psql('postgres', $origin);
isnt($position, '', 'original subscriber recorded the remote position');
my ($node, $subid, $slot, $cutoff) = split /\|/, $sub->safe_psql('postgres', q{
SELECT ddlsync.local_node_id(), s.oid, s.subslotname, pg_current_wal_insert_lsn()
FROM pg_subscription s
WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND s.subname = 'sales' AND NOT s.subenabled
  AND NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subid = s.oid AND pid IS NOT NULL)});
$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2, 42);
COMMIT});
$sub->wait_for_replay_catchup($standby);
$sub->stop('fast');
$standby->promote;
sub target { return $standby->safe_psql('postgres', shift); }
is(target($origin), $position, 'REC-13.subscriber@origin promotion preserved origin progress');
is(target('SELECT relid FROM ddlsync.managed_tables'), 'orders', 'REC-13.subscriber@registry registration survived');
is(target(q{SELECT srrelid::regclass, srsubstate FROM pg_subscription_rel
ORDER BY srrelid::regclass::text}), "ddlsync.ddl_channel|r\norders|r",
	'REC-13.subscriber@mapping channel and table remain READY');
is(target('SELECT * FROM orders'), '1', 'REC-13.subscriber@pending pending migration has not yet run');
my $check = qq{\\set node_id '$node'
\\set subid $subid
\\set slot $slot
\\set target_lsn '$cutoff'
\\set origin_lsn '$position'
\\i tools/subscriber_resume.sql};
my $wrong_slot = $check;
$wrong_slot =~ s/set slot sales/set slot other/;
my ($rc, undef, $err) = $standby->psql('postgres', $wrong_slot);
isnt($rc, 0, 'REC-17.ready@wrong-slot positions for a different slot cannot authorize resumption');
like($err, qr/different subscription or slot/, 'REC-17.ready@diagnostic slot mismatch is identified');
like(target($check), qr/subscriber positions and mappings match/,
	'REC-17.ready@preflight the promoted subscriber can resume its original stream');
target('ALTER SUBSCRIPTION sales ENABLE');
$pub->wait_for_catchup('sales');
is(target('SELECT * FROM orders ORDER BY id'), "1|5\n2|42", 'REC-13.subscriber@backlog queued transaction arrived once');
$pub->safe_psql('postgres', q{
ALTER TABLE orders RENAME COLUMN qty TO amount;
INSERT INTO orders VALUES (3, 7)});
$pub->wait_for_catchup('sales');
is(target('SELECT id, amount FROM orders ORDER BY id'), "1|5\n2|42\n3|7",
	'REC-13.subscriber@next new migration follows the queued transaction');
is(target(q{SELECT apply_error_count, sync_table_error_count
FROM pg_stat_subscription_stats WHERE subname = 'sales'}), '0|0', 'REC-13.subscriber@errors no replication errors');

$standby->stop;
$pub->stop;
done_testing();
