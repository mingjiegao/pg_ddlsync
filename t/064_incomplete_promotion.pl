# Copyright (c) 2026, PostgreSQL Global Development Group

# Deliberately promote a disconnected, stale test standby. Unlike replay
# pause, the last committed WAL never arrives, even during promotion.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (failover = true)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1)});
$pub->wait_for_catchup('sales');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$pub->backup('base');
$standby->init_from_backup($pub, 'base', has_streaming => 1);
$standby->start;
$pub->wait_for_replay_catchup($standby);
is($standby->safe_psql('postgres', 'TABLE orders'), '1', 'REC-15.stale@baseline standby has the baseline');
$standby->stop;
$pub->safe_psql('postgres', q{
BEGIN;
SET LOCAL synchronous_commit = on;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2, 42);
COMMIT});
$pub->wait_for_catchup('sales');
my $cutoff = $pub->safe_psql('postgres', 'SELECT pg_current_wal_flush_lsn()');
is($sub->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1|5\n2|42",
	'REC-15.stale@subscriber subscriber already received the migration');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
$pub->stop('immediate');
$standby->start;
is($standby->safe_psql('postgres',
	"SELECT pg_last_wal_replay_lsn() < '$cutoff'::pg_lsn"), 't',
	'REC-15.stale@position standby cannot reach the last committed WAL');
$standby->promote;
is($standby->safe_psql('postgres', 'TABLE orders'), '1',
	'REC-15.stale@rows promotion cannot reconstruct missing writes');
is($standby->safe_psql('postgres',
	q{SELECT count(*) FROM pg_replication_slots WHERE slot_name='sales'}), '0',
	'REC-15.no-sync@slot failover=true alone does not preserve an unsynchronized slot');
my ($rc, undef, $err) = $standby->psql('postgres', q{
SET pg_ddlsync.required_ddl_slots = 'sales';
ALTER TABLE orders ADD COLUMN price int});
isnt($rc, 0, 'REC-15.no-sync@rejected new migrations wait for reconciliation');
like($err, qr/required logical replication slot "sales" has no matching stream/,
	'REC-15.no-sync@diagnostic diagnostic identifies the missing destination');
is($standby->safe_psql('postgres', 'TABLE orders'), '1',
	'REC-15.no-sync@unchanged blocked DDL leaves the old schema unchanged');
$standby->stop;
$sub->stop;
done_testing();
