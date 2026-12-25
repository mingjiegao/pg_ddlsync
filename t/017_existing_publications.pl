# Copyright (c) 2026, PostgreSQL Global Development Group

# Attach pg_ddlsync to a running FOR ALL TABLES subscription.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $tables = q{
CREATE TABLE orders (id int PRIMARY KEY, amount int);
CREATE TABLE parent (v int);
CREATE TABLE child () INHERITS (parent);
CREATE TABLE region (id int) PARTITION BY LIST (id);
CREATE TABLE east PARTITION OF region FOR VALUES IN (1);
};
my $pub = PostgreSQL::Test::Cluster->new('pub');
$pub->init(allows_streaming => 'logical');
$pub->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
$pub->start;
$pub->safe_psql('postgres', qq{
$tables
INSERT INTO orders VALUES (1, 42);
CREATE PUBLICATION p_biz FOR ALL TABLES;
});
my $sub = node('sub', $tables);
subscribe($pub, $sub, 'live', 'p_biz', 'WITH (streaming = off)');
is($sub->safe_psql('postgres', 'SELECT * FROM orders'), '1|42',
	'native subscription has copied the existing row');

$pub->safe_psql('postgres', q{
CREATE SEQUENCE seq;
CREATE PUBLICATION "All tables" FOR ALL TABLES EXCEPT (TABLE ONLY parent, region),
    ALL SEQUENCES WITH (publish = 'insert', publish_via_partition_root = true);
CREATE PUBLICATION explicit_orders FOR TABLE orders;
CREATE PUBLICATION schema_orders FOR TABLES IN SCHEMA public;
CREATE PUBLICATION p_ddl FOR ALL TABLES;
});
my $business = q{
SELECT pubname, puballtables, puballsequences, pubinsert, pubupdate, pubviaroot,
       array(SELECT prrelid::regclass::text FROM pg_publication_rel r
             WHERE r.prpubid = p.oid AND r.prexcept
               AND prrelid::regclass::text NOT LIKE 'ddlsync.%' ORDER BY 1)
FROM pg_publication p WHERE pubname <> 'p_ddl' ORDER BY pubname};
my $original = $pub->safe_psql('postgres', $business);
my ($rc, $out, $err) = $pub->psql('postgres', 'CREATE EXTENSION pg_ddlsync');
isnt($rc, 0, 'START-04.base reserved publication name conflict aborts installation');
like($err, qr/p_ddl.*already has members/, 'name conflict identifies the existing publication');
is($pub->safe_psql('postgres', q{
SELECT puballtables FROM pg_publication WHERE pubname = 'p_ddl'}), 't',
	'the existing publication was not repurposed');
$pub->safe_psql('postgres', 'DROP PUBLICATION p_ddl');
$pub->safe_psql('postgres', 'BEGIN; CREATE EXTENSION pg_ddlsync; ROLLBACK');
is($pub->safe_psql('postgres', $business), $original, 'install rollback preserves publications');
$pub->safe_psql('postgres', q{
CREATE EXTENSION pg_ddlsync;
DROP EXTENSION pg_ddlsync;
CREATE EXTENSION pg_ddlsync;
});
is($pub->safe_psql('postgres', $business), $original,
	'START-03.all-with-exclusions preserves exclusions, sequence membership and options');
is($pub->safe_psql('postgres', q{
SELECT pubname, tablename FROM pg_publication_tables WHERE schemaname = 'ddlsync'}),
	'p_ddl|ddl_channel', 'only p_ddl publishes the channel and no publication publishes the registry')
  or BAIL_OUT('business publications contain extension tables');
is($pub->safe_psql('postgres', q{
SELECT tablename FROM pg_publication_tables WHERE pubname = 'All tables' ORDER BY 1}),
	"child\norders", 'excluded parent does not exclude its inheritance child');
is($pub->safe_psql('postgres', q{
SELECT tablename FROM pg_publication_tables WHERE pubname = 'explicit_orders'}),
	'orders', 'START-03.explicit retains the selected table');
is($pub->safe_psql('postgres', q{
SELECT tablename FROM pg_publication_tables WHERE pubname = 'schema_orders' ORDER BY 1}),
	"child\neast\norders\nparent", 'START-03.schema retains the business schema');

$sub->safe_psql('postgres', 'CREATE SEQUENCE seq');
$sub->safe_psql('postgres', q{
ALTER SUBSCRIPTION live ADD PUBLICATION p_ddl, explicit_orders, schema_orders, "All tables"});
$sub->wait_for_subscription_sync($pub, 'live');
$pub->poll_query_until('postgres', q{
SELECT EXISTS (SELECT FROM pg_stat_replication r JOIN pg_stat_activity a USING (pid)
               WHERE r.application_name = 'live' AND r.state = 'streaming'
                 AND a.query LIKE '%p_ddl%')})
  or die 'sender did not restart with p_ddl';

$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2, 100, 8);
});
$pub->wait_for_catchup('live');
is($sub->safe_psql('postgres', 'SELECT * FROM orders ORDER BY id'),
	"1|42|5\n2|100|8", 'existing subscription carries DDL and new rows');
$sub->stop;
$pub->stop;
done_testing();
