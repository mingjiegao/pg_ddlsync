# Copyright (c) 2026, PostgreSQL Global Development Group

# The old subscriber has acknowledged a change that its standby has not seen.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $standby = PostgreSQL::Test::Cluster->new('standby');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY, qty int DEFAULT 5);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders (id) VALUES (1);
INSERT INTO payments VALUES (1)});
$pub->wait_for_catchup('sales');

sub pause_sales
{
	$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
	$sub->poll_query_until('postgres', q{
SELECT NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subname = 'sales' AND pid IS NOT NULL)})
	  or die 'old subscription workers still running';
	$pub->poll_query_until('postgres',
		q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'})
	  or die 'old subscriber still connected';
}

pause_sales();
my $positions = q{
SELECT ddlsync.local_node_id(), s.oid, pg_current_wal_insert_lsn(), o.remote_lsn
FROM pg_subscription s JOIN pg_replication_origin_status o ON o.external_id = 'pg_' || s.oid
WHERE s.subname = 'sales'};
my (undef, undef, $old_cutoff, $old_origin) =
  split /\|/, $sub->safe_psql('postgres', $positions);

# Keep a physical copy with the subscription disabled so that we can check
# its progress after promotion, before any worker starts consuming new WAL.
$sub->backup('base');
$standby->init_from_backup($sub, 'base', has_streaming => 1);
$standby->start;
$sub->wait_for_replay_catchup($standby);
$standby->stop;
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE orders ALTER COLUMN qty SET DEFAULT 77;
UPDATE orders SET qty = 99 WHERE id = 1;
INSERT INTO orders (id) VALUES (2);
INSERT INTO payments VALUES (2);
COMMIT});
$pub->wait_for_catchup('sales');
pause_sales();
my ($node, $subid, $cutoff, $origin) = split /\|/, $sub->safe_psql('postgres', $positions);
is($pub->safe_psql('postgres', qq{
SELECT '$old_origin'::pg_lsn < '$origin'::pg_lsn AND '$origin'::pg_lsn <= confirmed_flush_lsn
FROM pg_replication_slots WHERE slot_name = 'sales'}), 't',
	'REC-17.behind@acknowledged publisher already received acknowledgement of the missing transaction');
my $data = q{
SELECT id, qty FROM orders ORDER BY id;
SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'orders'::regclass};
is($sub->safe_psql('postgres', $data), "1|99\n2|77\n77", 'REC-17.behind@subscriber original subscriber applied DDL and DML');
$sub->stop('fast');
$standby->start;
$standby->promote;

sub rejected
{
	my ($physical, $remote, $reason, $case) = @_;
	my ($rc, undef, $err) = $standby->psql('postgres', qq{\\set node_id '$node'
\\set subid $subid
\\set slot sales
\\set target_lsn '$physical'
\\set origin_lsn '$remote'
\\i tools/subscriber_resume.sql});
	isnt($rc, 0, "$case\@rejected resume check fails");
	like($err, $reason, "$case\@diagnostic reports the cause");
}

rejected($cutoff, $origin, qr/physical replay behind cutoff/, 'REC-17.behind');
rejected($old_cutoff, $origin, qr/subscription origin mismatch/, 'REC-17.origin');
rejected($old_cutoff, '0/0', qr/invalid positions/, 'REC-17.unknown');
is($standby->safe_psql('postgres',
	q{SELECT subenabled FROM pg_subscription WHERE subname = 'sales'}), 'f',
	'REC-17.unknown@disabled the check leaves the subscription disabled');

# Deliberately ignore the failed check in this disposable cluster. New rows
# arrive with the source values even though old rows and the default diverge.
$standby->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
$pub->safe_psql('postgres', 'INSERT INTO orders (id) VALUES (3); INSERT INTO payments VALUES (3)');
check_payment($standby, 'sales', 3);
is($standby->safe_psql('postgres', q{
SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'sales'}),
	'0', 'REC-17.marker@errors no apply error points to the missing transaction');
is($standby->safe_psql('postgres', $data), "1|5\n3|77\n5",
	'REC-17.marker@rows the fresh payment cannot prove that earlier changes arrived');

$standby->stop;
$pub->stop;
done_testing();
