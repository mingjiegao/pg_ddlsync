# Copyright (c) 2026, PostgreSQL Global Development Group

# Reuse both data directories after replacing a compatible 1.0 binary.
# Only PATH changes. Neither installation is modified.
use strict;
use warnings FATAL => 'all';
use Test::More;
use Config;
use t::DDLSync qw(node subscribe);

my $previous = $ENV{PG_DDLSYNC_PREVIOUS_INSTALL};
plan skip_all => 'set PG_DDLSYNC_PREVIOUS_INSTALL to a compatible PostgreSQL 19 installation'
  unless $previous;
die 'missing previous pg_ctl' unless -x "$previous/bin/pg_ctl$Config{_exe}";
my ($pub, $sub);
my $labels = q{CREATE TYPE stage AS ENUM ('draft', 'done')};
my $rows = 'SELECT id, advanced FROM orders ORDER BY id';
my $registry = 'SELECT relid FROM ddlsync.managed_tables';
my $report = q{\i tools/schema.sql};
my ($origin, $definition, $old_bindir, $legacy);
my $price = '12.34';
my $bindir = q{SELECT setting FROM pg_config WHERE name='BINDIR'};
{
	local $ENV{PATH} = "$previous/bin$Config{path_sep}$ENV{PATH}";
	$pub = node('pub', "$labels; CREATE PUBLICATION p_biz FOR ALL TABLES");
	$sub = node('sub', $labels);
	# Exercise decimal commas when available, including the old literal
	# "$ 12,34" which a C-locale reader would interpret as 1234.00.
	for my $locale ('es_AR.UTF-8', 'de_DE.UTF-8')
	{
		next if $pub->psql('postgres', "SET lc_monetary = '$locale'");
		$_->safe_psql('postgres', "ALTER DATABASE postgres SET lc_monetary = '$locale'")
		  for ($pub, $sub);
		$price = '12,34';
		last;
	}
	subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
	$pub->safe_psql('postgres', q{
CREATE TABLE orders (
    id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    history stage[],
    advanced boolean GENERATED ALWAYS AS (history[2] > history[1]) STORED);
SELECT ddlsync.register_table('orders');
INSERT INTO orders (history) VALUES ('{draft,done}')});
	$pub->wait_for_catchup('sales');
	$old_bindir = $pub->safe_psql('postgres', $bindir);
	$origin = $pub->safe_psql('postgres', 'SELECT ddlsync.local_node_id()');
	$definition = $pub->safe_psql('postgres', $report);
	is($sub->safe_psql('postgres', $rows), '1|t', 'pre-upgrade data arrived');
	is($sub->safe_psql('postgres', $report), $definition, 'pre-upgrade definitions agree');
	$legacy = $pub->safe_psql('postgres',
		'SELECT protocol_version FROM ddlsync.ddl_channel LIMIT 1') eq '1';
	if ($legacy)
	{
		$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
		$pub->poll_query_until('postgres',
			"SELECT NOT active FROM pg_replication_slots WHERE slot_name='sales'")
		  or die 'old sender still running';
		$pub->safe_psql('postgres', qq{ALTER TABLE orders ADD COLUMN paid money DEFAULT '$price'});
	}
	$sub->stop;
	$pub->stop;
}

# A new worker cannot infer the locale of a queued protocol 1 constant.
# Rehearse draining it on the previous build before retrying the upgrade.
if ($legacy)
{
	$pub->start;
	$sub->start;
	my $offset = -s $sub->logfile;
	$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
	$sub->poll_query_until('postgres', q{
SELECT NOT subenabled OR EXISTS (SELECT FROM pg_attribute
    WHERE attrelid='orders'::regclass AND attname='paid')
FROM pg_subscription WHERE subname='sales'})
	  or die 'no outcome for the legacy event';
	ok($sub->log_contains(qr/unsupported pg_ddlsync protocol version 1/, $offset),
		'queued old format is rejected before replay');
	is($sub->safe_psql('postgres', $report), $definition, 'no partial backfill');
	$sub->stop;
	$pub->stop;

	local $ENV{PATH} = "$previous/bin$Config{path_sep}$ENV{PATH}";
	$pub->start;
	$sub->start;
	$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
	$pub->wait_for_catchup('sales');
	is($sub->safe_psql('postgres', 'SELECT paid::numeric FROM orders'), '12.34',
		'previous build drains its pending backfill');
	$definition = $pub->safe_psql('postgres', $report);
	$sub->stop;
	$pub->stop;
}

$pub->start;
$sub->start;
isnt($pub->safe_psql('postgres', $bindir), $old_bindir, 'restarted under a different installation');
$pub->wait_for_catchup('sales');
is($pub->safe_psql('postgres', 'SELECT ddlsync.local_node_id()'), $origin,
	'publisher retains its identity');
for my $n ($pub, $sub)
{
	is($n->safe_psql('postgres', $registry), 'orders', 'registration survived');
	is($n->safe_psql('postgres', $report), $definition, 'definition survived');
	is($n->safe_psql('postgres', $rows), '1|t', 'historical values survived');
}
$pub->safe_psql('postgres', q{
SET pg_ddlsync.required_ddl_slots = 'sales';
SELECT ddlsync.refresh_table('orders');
ALTER TABLE orders ADD COLUMN qty int DEFAULT 7;
UPDATE orders SET qty = qty + 1 WHERE id = 1;
INSERT INTO orders (history) VALUES ('{done,draft}')});
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', 'SELECT id, advanced, qty FROM orders ORDER BY id'),
	"1|t|8\n2|f|7", 'refresh, backfill, update and next identity survive upgrade');
if ($legacy)
{
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', 'SELECT paid::numeric FROM orders ORDER BY id'),
			"12.34\n12.34", "old backfill and new write agree for $price on " . $node->name);
	}
}
is($sub->safe_psql('postgres', $report), $pub->safe_psql('postgres', $report),
	'new definitions agree');
$sub->stop;
$pub->stop;
done_testing();
