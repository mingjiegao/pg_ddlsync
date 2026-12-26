# Copyright (c) 2026, PostgreSQL Global Development Group

# Constant defaults must survive a round trip through the DDL channel.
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
	$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_ddlsync'
datestyle = 'ISO, MDY'
timezone = 'UTC'
});
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
}
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $connstr = $pub->connstr . ' dbname=postgres';
$sub->safe_psql('postgres',
	"CREATE SUBSCRIPTION sub_constants CONNECTION '$connstr' PUBLICATION p_ddl, p_biz");
$sub->wait_for_subscription_sync($pub, 'sub_constants');

my $settings = q{
SET DateStyle = 'SQL, DMY';
SET extra_float_digits = -8;
SET TIME ZONE 'Asia/Shanghai';
};
my $show = q{SELECT current_setting('DateStyle'), current_setting('extra_float_digits')};
my $expected = 'SQL, DMY|-8';
my $bootstrap = q{
CREATE TABLE shipment (
    id int PRIMARY KEY,
    booked date DEFAULT DATE '2025-05-07',
    rate float8 DEFAULT '0.98765432198765'::float8);
DO $$ BEGIN PERFORM ddlsync.register_table('shipment'); END $$;
};
is($pub->safe_psql('postgres', $settings . $bootstrap . $show),
	$expected, 'registration restores publisher session settings');
$pub->wait_for_catchup('sub_constants');

# Use identical output settings for catalog comparisons on both nodes.
my $normalize = q{SET DateStyle = 'ISO, MDY'; SET extra_float_digits = 3;};
my $defaults = $normalize . q{
SELECT adnum, pg_get_expr(adbin, adrelid) FROM pg_attrdef
WHERE adrelid = 'shipment'::regclass ORDER BY adnum};
is($sub->safe_psql('postgres', $defaults), $pub->safe_psql('postgres', $defaults),
	'bootstrap preserves date and floating-point defaults');

# The first row is backfilled independently on each node.
$pub->safe_psql('postgres', 'INSERT INTO shipment (id) VALUES (1)');
my $alter = q{
ALTER TABLE shipment
    ADD COLUMN due date DEFAULT DATE '2025-01-02',
    ADD COLUMN fee float8 DEFAULT '0.12345678912345'::float8,
    ADD COLUMN departure timestamptz DEFAULT TIMESTAMPTZ '2025-01-02 01:30:00+09';
};
is($pub->safe_psql('postgres', $settings . 'BEGIN;' . $alter . 'ROLLBACK;' . $show),
	$expected, 'rollback restores publisher session settings');
is($pub->safe_psql('postgres', $settings . $alter . $show),
	$expected, 'successful ALTER restores publisher session settings');
$pub->wait_for_catchup('sub_constants');
is($sub->safe_psql('postgres', $defaults), $pub->safe_psql('postgres', $defaults),
	'incremental DDL preserves the catalog defaults');

my $rows = $normalize . q{
SELECT id, due, float8send(fee), extract(epoch FROM departure) FROM shipment ORDER BY id};
for my $probe (
	['MIX-08.date-style', "due = DATE '2025-01-02'"],
	['MIX-08.float-precision', "float8send(fee) = float8send('0.12345678912345'::float8)"],
	['MIX-08.time-zone', "departure = TIMESTAMPTZ '2025-01-01 16:30:00+00'"])
{
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', "SELECT $probe->[1] FROM shipment WHERE id = 1"),
			't', "$probe->[0]\@" . $node->name . " exact historical value");
	}
}

# New inserts carry the publisher's values and can mask a bad backfill.
$pub->safe_psql('postgres', 'INSERT INTO shipment (id) VALUES (2)');
$pub->wait_for_catchup('sub_constants');
is($sub->safe_psql('postgres', $rows), $pub->safe_psql('postgres', $rows),
	'both historical and newly inserted rows match');

$sub->stop;
$pub->stop;
done_testing();
