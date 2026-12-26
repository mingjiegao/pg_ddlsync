# Copyright (c) 2026, PostgreSQL Global Development Group

# Distinguish an inactive slot from a lost one after physical promotion.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$pub->backup('base');
$standby->init_from_backup($pub, 'base', has_streaming => 1);
$standby->start;
subscribe($pub, $sub, 'sales', undef, 'WITH (failover = false)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1)});
$pub->wait_for_catchup('sales');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
my $inactive = q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'};
$pub->poll_query_until('postgres', $inactive) or die 'subscriber still connected';

my $strict = 'SET pg_ddlsync.require_ready_ddl = on;';
my $alter = 'ALTER TABLE orders ADD COLUMN qty int DEFAULT 5';
my $state = q{
SELECT relid, (SELECT count(*) FROM ddlsync.ddl_channel),
       (SELECT count(*) FROM pg_attribute WHERE attrelid = relid AND attnum > 0)
FROM ddlsync.managed_tables};
my $before = $pub->safe_psql('postgres', $state);
sub blocked
{
	my ($node, $sql, $reason, $action) = @_;
	my ($case, $mode) = $action ? ('REC-12.absent', "-$action") : ('REC-12.reconnect', '');
	my ($rc, undef, $err) = $node->psql('postgres', "$strict $sql");
	isnt($rc, 0, "$case\@rejected$mode blocked $sql");
	like($err, $reason, "$case\@diagnostic$mode error explains slot readiness");
	is($node->safe_psql('postgres', $state), $before,
		"$case\@unchanged$mode registration, channel and column count are unchanged");
}

blocked($pub, $alter, qr/logical replication slot "sales" is not ready/);
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
$pub->wait_for_catchup('sales');
$pub->safe_psql('postgres', "$strict $alter");
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', 'SELECT qty FROM orders'), '5',
	'REC-12.reconnect@rows migration succeeds after the stream returns');
$before = $pub->safe_psql('postgres', $state);
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
$pub->wait_for_replay_catchup($standby);
$pub->stop('fast');
$standby->promote;
is($standby->safe_psql('postgres', q{
SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'sales'}), '0',
	'REC-12.absent@slot ordinary slot did not survive promotion');
for my $action (['add', 'ALTER TABLE orders ADD COLUMN note text'], ['drop', 'DROP TABLE orders'],
	['rename', 'ALTER TABLE orders RENAME TO invoices'], ['index', 'CREATE INDEX by_qty ON orders(qty)'])
{
	blocked($standby, $action->[1], qr/no ready logical replication slot/, $action->[0]);
}
$standby->safe_psql('postgres', "$strict ALTER TABLE orders SET (fillfactor=80)");
is($standby->safe_psql('postgres', $state), $before, 'REC-12.absent@local local settings still work');
$standby->safe_psql('postgres', 'ALTER TABLE orders ADD COLUMN note text');
is($standby->safe_psql('postgres', $state), 'orders|3|3',
	'REC-12.absent@offline default behavior still captures offline migrations');
$sub->stop;
$standby->stop;
done_testing();
