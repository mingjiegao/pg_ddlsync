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
isnt($clone, $source, 'a template clone has its own origin');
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
	'DDL and data reach a database cloned from the publisher');
is($cluster->safe_psql('postgres', 'SELECT DISTINCT origin_node FROM ddlsync.ddl_channel'),
	$source, 'published events carry the SQL-visible node identity');
done_testing();
