# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node);
use Test::More;

my $cluster = node('cluster');
my $identity = 'SELECT ddlsync.local_node_id()';
my $source = $cluster->safe_psql('postgres', $identity);
$cluster->safe_psql('template1', 'CREATE DATABASE replica TEMPLATE postgres');
my $clone = $cluster->safe_psql('replica', $identity);
isnt($clone, $source, 'REC-06.template-clone@identity a template clone has its own origin');
$cluster->safe_psql('postgres', 'ALTER DATABASE replica RENAME TO target');
$cluster->restart;
is($cluster->safe_psql('postgres', $identity), $source, 'source survives restart');
is($cluster->safe_psql('target', $identity), $clone, 'clone survives rename and restart');

# A same-cluster subscription needs a slot created in a separate transaction.
$cluster->safe_psql('postgres', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
$cluster->safe_psql('postgres',
	"SELECT pg_create_logical_replication_slot('from_source', 'pgoutput')");
my $conn = $cluster->connstr . ' dbname=postgres';
$cluster->safe_psql('target',
	"CREATE SUBSCRIPTION from_source CONNECTION '$conn' PUBLICATION p_ddl, p_biz
	 WITH (create_slot = false, copy_data = false, disable_on_error = true)");
$cluster->wait_for_catchup('from_source');
$cluster->safe_psql('postgres', q{
CREATE TABLE orders(id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders(id) VALUES (7)});
$cluster->wait_for_catchup('from_source');
is($cluster->safe_psql('target', 'SELECT * FROM orders'), '7|3',
	'REC-06.template-clone@rows DDL and data reach the renamed, restarted clone');
is($cluster->safe_psql('postgres', 'SELECT DISTINCT origin_node FROM ddlsync.ddl_channel'),
	$source, 'REC-06.template-clone@origin published events carry the SQL-visible node identity');

# A physical standby must take over the existing origin, including its
# registrations. Quiesce the local subscriber before the physical backup.
$cluster->safe_psql('target', 'ALTER SUBSCRIPTION from_source DISABLE');
$cluster->poll_query_until('postgres', q{
SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'from_source'})
  or die 'local subscriber still active';
$cluster->backup('physical');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($cluster, 'physical', has_streaming => 1);
$standby->start;
$cluster->wait_for_catchup($standby);
is($standby->safe_psql('postgres', $identity), $source,
	'REC-06.promoted-physical-standby@standby physical standby keeps the publisher identity');
$cluster->stop;
$standby->promote;
is($standby->safe_psql('postgres', $identity), $source,
	'REC-06.promoted-physical-standby@identity promotion keeps the original identity');

# Slots do not travel in a base backup. Reconnect the matching target
# using a fresh slot on the promoted database before the next migration.
$standby->safe_psql('postgres',
	"SELECT pg_create_logical_replication_slot('from_source', 'pgoutput')");
my $new_conn = $standby->connstr . ' dbname=postgres';
$standby->safe_psql('target', "ALTER SUBSCRIPTION from_source CONNECTION '$new_conn'");
$standby->safe_psql('target', 'ALTER SUBSCRIPTION from_source ENABLE');
$standby->wait_for_catchup('from_source');
$standby->safe_psql('postgres', q{
ALTER TABLE orders ADD COLUMN price int DEFAULT 8;
INSERT INTO orders VALUES (8, 4, 12)});
$standby->wait_for_catchup('from_source');
is($standby->safe_psql('target', 'SELECT * FROM orders ORDER BY id'), "7|3|8\n8|4|12",
	'REC-06.promoted-physical-standby@rows old and new rows use the next migration on the promoted publisher');
$standby->stop;
done_testing();
