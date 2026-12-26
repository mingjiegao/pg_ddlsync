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
CREATE TABLE orders (id int PRIMARY KEY, qty int);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1, 8);
CREATE SCHEMA "Order Details";
CREATE TABLE "Order Details"."Line Items"(id int PRIMARY KEY, qty int);
CREATE TABLE public."Line Items"(id int PRIMARY KEY);
SELECT ddlsync.register_table('"Order Details"."Line Items"');
CREATE INDEX by_qty ON "Order Details"."Line Items" (qty);
INSERT INTO "Order Details"."Line Items" VALUES (1, 9)});
$pub->wait_for_catchup('sync');

sub restore_publisher
{
	my ($source, $name, @options) = @_;
	my $archive = PostgreSQL::Test::Utils::tempdir() . '/pub.dump';
	$source->command_ok(['pg_dump', '-Fc', '-f', $archive, @options, 'postgres'],
		"dump the publisher for $name");
	my $db = PostgreSQL::Test::Cluster->new($name);
	$db->init(allows_streaming => 'logical');
	$db->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
	$db->start;
	# Advance the OID counter independently before restoring.
	$db->safe_psql('postgres', q{
CREATE TABLE unrelated(id int PRIMARY KEY, info text);
DROP TABLE unrelated});
	$db->command_ok(['pg_restore', '--exit-on-error', '-d', 'postgres', $archive],
		"restore $name without filtering publications");
	return $db;
}

my $restored = restore_publisher($pub, 'restored');
my @inventory = ('orders', '"Order Details"."Line Items"');
for my $table (@inventory)
{
	my $case = $table eq 'orders' ? 'REC-04.ordinary-names' : 'REC-04.same-name-different-schemas';
	my $id = "SELECT '$table'::regclass::oid";
	isnt($restored->safe_psql('postgres', $id), $pub->safe_psql('postgres', $id),
		"$case\@oid $table has a different OID after restore");
}
my $registry = q{SELECT relid, registered_at FROM ddlsync.managed_tables ORDER BY relid::text};
is($restored->safe_psql('postgres', $registry), $pub->safe_psql('postgres', $registry),
	'REC-04.same-name-different-schemas@inventory registration refers to the right schema and preserves the original timestamps');
is($restored->safe_psql('postgres', 'SELECT count(*) FROM ddlsync.ddl_channel'), '0',
	'REC-04.ordinary-names@history no historical events are restored or recaptured');
is($restored->safe_psql('postgres', q{
SELECT pubname, tablename, pubinsert, pubupdate, pubdelete, pubtruncate
FROM pg_publication_tables JOIN pg_publication USING (pubname)
WHERE schemaname = 'ddlsync' OR pubname = 'p_ddl'}),
	'p_ddl|ddl_channel|t|f|f|f', 'REC-04.ordinary-names@channel only the insert-only channel is published, exactly once');
my $rows = q{SELECT 'orders', * FROM orders ORDER BY id;
SELECT 'items', * FROM "Order Details"."Line Items" ORDER BY id;
SELECT 'other', * FROM public."Line Items" ORDER BY id};
is($restored->safe_psql('postgres', $rows), "orders|1|8\nitems|1|9",
	'REC-04.ordinary-names@restored business data was restored');
is($restored->safe_psql('postgres', $rows), $sub->safe_psql('postgres', $rows),
	'REC-04.ordinary-names@baseline restored rows match the quiescent target');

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
CREATE INDEX orders_qty ON orders (qty);
INSERT INTO orders VALUES (2, 41);
CREATE INDEX after_restore ON "Order Details"."Line Items" (id, qty);
INSERT INTO "Order Details"."Line Items" VALUES (2, 42)});
$restored->wait_for_catchup('resumed');
is($sub->safe_psql('postgres', q{SELECT to_regclass('"Order Details".after_restore') IS NOT NULL}),
	't', 'REC-04.same-name-different-schemas@index the index reaches the intended schema');
is($sub->safe_psql('postgres', q{SELECT * FROM "Order Details"."Line Items" ORDER BY id}),
	"1|9\n2|42", 'REC-04.same-name-different-schemas@rows new rows arrive without duplicating old data');
is($sub->safe_psql('postgres', q{
SELECT to_regclass('orders_qty') IS NOT NULL;
SELECT * FROM orders ORDER BY id}), "t\n1|8\n2|41",
	'REC-04.ordinary-names@rows the new index and row follow the restored registration');

# Simulate an older dump with business data but no registration rows.
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION resumed');
my $legacy = restore_publisher($restored, 'legacy',
	'--exclude-table-data=ddlsync.managed_tables');
is($legacy->safe_psql('postgres', $registry), '',
	'REC-05.base@missing a legacy archive cannot supply the missing registrations');
is($legacy->safe_psql('postgres', $rows), $sub->safe_psql('postgres', $rows),
	'REC-05.base@baseline match all target data before reconnecting without an initial copy');
subscribe($legacy, $sub, 'recovered', undef, 'WITH (copy_data = false)');
for my $table (@inventory)
{
	$legacy->safe_psql('postgres', "SELECT ddlsync.register_table('$table')");
}
my $listed = q{SELECT relid FROM ddlsync.managed_tables ORDER BY relid::text COLLATE "C"};
is($legacy->safe_psql('postgres', $listed), join("\n", sort @inventory),
	'REC-05.base@inventory rebuild exactly the independent inventory, leaving the namesake unmanaged');
$legacy->safe_psql('postgres', q{
ALTER TABLE orders ADD COLUMN note text;
INSERT INTO orders VALUES (3, 10, 'resumed');
CREATE INDEX recovered_qty ON "Order Details"."Line Items" (qty, id)});
$legacy->wait_for_catchup('recovered');
is($sub->safe_psql('postgres', q{
SELECT note FROM orders WHERE id = 3;
SELECT to_regclass('"Order Details".recovered_qty') IS NOT NULL}), "resumed\nt",
	'REC-05.base@rows re-enrolled tables receive fresh DDL and data');
done_testing();
