# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sync');
$sub->safe_psql('postgres', 'CREATE TABLE public."Line Items"(id int PRIMARY KEY)');
$pub->safe_psql('postgres', q{
CREATE SCHEMA "Order Details";
CREATE TABLE "Order Details"."Line Items"(id int PRIMARY KEY, qty int);
CREATE TABLE public."Line Items"(id int PRIMARY KEY);
SELECT ddlsync.register_table('"Order Details"."Line Items"');
CREATE INDEX by_qty ON "Order Details"."Line Items" (qty);
INSERT INTO "Order Details"."Line Items" VALUES (1, 9)});
$pub->wait_for_catchup('sync');

my $archive = PostgreSQL::Test::Utils::tempdir() . '/pub.dump';
$pub->command_ok(['pg_dump', '-Fc', '-f', $archive, 'postgres'], 'dump a live publisher');
my $restored = PostgreSQL::Test::Cluster->new('restored');
$restored->init(allows_streaming => 'logical');
$restored->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
$restored->start;
# Advance the OID counter independently before restoring into the empty database.
$restored->safe_psql('postgres', q{
CREATE TABLE unrelated(id int PRIMARY KEY, info text);
DROP TABLE unrelated});
$restored->command_ok(['pg_restore', '--exit-on-error', '-d', 'postgres', $archive],
	'restore the full archive without filtering publications');

my $id = q{SELECT '"Order Details"."Line Items"'::regclass::oid};
isnt($restored->safe_psql('postgres', $id), $pub->safe_psql('postgres', $id),
	'the restored table has a different OID');
my $registry = q{SELECT relid::regclass, registered_at FROM ddlsync.managed_tables};
is($restored->safe_psql('postgres', $registry), $pub->safe_psql('postgres', $registry),
	'registration refers to the right schema and preserves the original timestamp');
is($restored->safe_psql('postgres', 'SELECT count(*) FROM ddlsync.ddl_channel'), '0',
	'no historical events are restored or recaptured');
is($restored->safe_psql('postgres', q{
SELECT pubname, tablename FROM pg_publication_tables WHERE schemaname = 'ddlsync'}),
	'p_ddl|ddl_channel', 'only the channel is published, exactly once');
is($restored->safe_psql('postgres', q{SELECT * FROM "Order Details"."Line Items"}),
	'1|9', 'business data was restored');

# Declarations that would change the channel must still fail.
for my $sql (
	"CREATE PUBLICATION p_ddl WITH (publish = 'insert, update')",
	"ALTER PUBLICATION p_ddl ADD TABLE ONLY ddlsync.ddl_channel (event_id)",
	"ALTER PUBLICATION p_ddl ADD TABLE ONLY ddlsync.ddl_channel WHERE (true)",
	"ALTER PUBLICATION p_ddl ADD TABLE ONLY ddlsync.managed_tables",
	"ALTER PUBLICATION p_ddl DROP TABLE ONLY ddlsync.ddl_channel")
{
	my ($rc, $out, $err) = $restored->psql('postgres', $sql);
	isnt($rc, 0, "reject $sql");
}

# The source has remained quiescent since the backup. Both peers have the
# same data, so reconnect with a new slot and no second initial copy.
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sync');
subscribe($restored, $sub, 'resumed', undef, 'WITH (copy_data=false)');
$restored->safe_psql('postgres', q{
CREATE INDEX after_restore ON "Order Details"."Line Items" (id, qty);
INSERT INTO "Order Details"."Line Items" VALUES (2, 42)});
$restored->wait_for_catchup('resumed');
is($sub->safe_psql('postgres', q{SELECT to_regclass('"Order Details".after_restore') IS NOT NULL}),
	't', 'the next index reaches the reconnected subscriber');
is($sub->safe_psql('postgres', q{SELECT * FROM "Order Details"."Line Items" ORDER BY id}),
	"1|9\n2|42", 'new rows arrive without duplicating old data');
done_testing();
