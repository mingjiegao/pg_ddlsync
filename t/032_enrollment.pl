# Copyright (c) 2026, PostgreSQL Global Development Group

# Enroll empty, preseeded and initially incompatible targets on one live stream.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $tables = q{
CREATE TABLE ready (id int PRIMARY KEY);
CREATE TABLE preseeded (id int PRIMARY KEY);
INSERT INTO preseeded VALUES (1);
CREATE TABLE payments (id int PRIMARY KEY)};
my $pub = node('pub', "$tables; CREATE PUBLICATION p_biz FOR TABLE ready, preseeded, payments");
my $sub = node('sub', $tables);
$sub->append_conf('postgresql.conf', "wal_retrieve_retry_interval = '200ms'");
$sub->reload;
my $initial = q{
SELECT (SELECT count(*) FROM ready), (SELECT count(*) FROM payments), id FROM preseeded};
is($sub->safe_psql('postgres', $initial), $pub->safe_psql('postgres', $initial),
	'verify all existing rows before omitting initial copy');
subscribe($pub, $sub, 'enroll', undef, 'WITH (copy_data = false)');

$_->safe_psql('postgres', 'CREATE TABLE unmapped (id int PRIMARY KEY)') for ($pub, $sub);
$pub->safe_psql('postgres', 'ALTER PUBLICATION p_biz ADD TABLE unmapped');
for my $case (['ready', 'JOIN-02.ready'], ['unmapped', 'JOIN-02.new-unmapped'],
	['preseeded', 'JOIN-03.preseeded'])
{
	my ($table, $id) = @$case;
	my $identity = "SELECT '$table'::regclass::oid";
	my $original = $sub->safe_psql('postgres', $identity);
	$pub->safe_psql('postgres', qq{
SELECT ddlsync.register_table('$table');
ALTER TABLE $table ADD COLUMN qty int DEFAULT 4;
INSERT INTO $table VALUES (2, 7)});
	$pub->wait_for_catchup('enroll');
	is($sub->safe_psql('postgres', $identity), $original, "$id\@identity reuses the existing table");
	is($sub->safe_psql('postgres', "SELECT * FROM $table ORDER BY id"),
		$table eq 'preseeded' ? "1|4\n2|7" : '2|7', "$id\@rows preserves history and new writes");
}

# Verify one mismatched field at a time. An unrelated payment queued after
# the failed registration must not arrive until the original event succeeds.
my $marker = 0;
sub repair_enrollment
{
	my ($id, $source, $target, $diagnostic, $fix, $populated, $probe) = @_;
	$probe //= 'DEFAULT';
	my $table = 'orders_' . ++$marker;
	my $seed = $populated ? "INSERT INTO $table (id) VALUES (1);" : '';
	my $create = "CREATE TABLE $table (id int PRIMARY KEY, ";
	$pub->safe_psql('postgres', qq{
$create $source);
$seed
ALTER PUBLICATION p_biz ADD TABLE $table});
	$sub->safe_psql('postgres', "$create $target)") if defined $target;

	my $offset = -s $sub->logfile;
	$pub->safe_psql('postgres', qq{
SELECT ddlsync.register_table('$table');
INSERT INTO payments VALUES ($marker)});
	$sub->wait_for_log(qr/ERROR:.*$table.*$diagnostic/, $offset);
	my $state = qq{
SELECT (SELECT count(*) FROM ddlsync.managed_tables WHERE relid = to_regclass('$table')),
       (SELECT count(*) FROM payments WHERE id = $marker)};
	is($sub->safe_psql('postgres', $state), '0|0', "$id\@blocked registration and payment are blocked");

	if ($populated)
	{
		# Reconcile at a known point before refreshing the mapping.
		$sub->safe_psql('postgres', "$create $source)") unless defined $target;
		$sub->safe_psql('postgres', $seed);
		$sub->safe_psql('postgres',
			'ALTER SUBSCRIPTION enroll REFRESH PUBLICATION WITH (copy_data = false)');
	}
	else
	{
		$sub->safe_psql('postgres', "ALTER TABLE $table $fix");
	}
	$pub->wait_for_catchup('enroll');
	is($sub->safe_psql('postgres', $state), '1|1', "$id\@resume registration and payment resume once");
	$pub->safe_psql('postgres', "INSERT INTO $table VALUES (2, $probe)");
	$pub->wait_for_catchup('enroll');
	my $rows = "SELECT id, qty FROM $table ORDER BY id";
	is($sub->safe_psql('postgres', $rows), $pub->safe_psql('postgres', $rows),
		"$id\@rows old and new rows match after repair");
}

my $quantity = 'qty int NOT NULL DEFAULT 4';
repair_enrollment('JOIN-04.missing-table', $quantity, undef, 'does not exist', undef, 1);
repair_enrollment('JOIN-04.unmapped-table', $quantity, $quantity, 'not in READY', undef, 1);
for my $case (
	['column-name', 'units int NOT NULL DEFAULT 4', 'RENAME COLUMN units TO qty'],
	['type', 'qty bigint NOT NULL DEFAULT 4', 'ALTER COLUMN qty TYPE int'],
	['nullability', 'qty int DEFAULT 4', 'ALTER COLUMN qty SET NOT NULL'])
{
	my ($kind, $target, $fix) = @$case;
	repair_enrollment("JOIN-05.$kind", $quantity, $target,
		'column layout does not match', $fix, 0);
}
for my $case (
	['length', 'varchar(32)', 'varchar(8)', "'larger than eight'"],
	['precision', 'numeric(12,2)', 'numeric(5,2)', '123456.78'])
{
	my ($kind, $type, $narrow, $value) = @$case;
	repair_enrollment("TYPE-03.$kind", "qty $type", "qty $narrow",
		'column layout does not match', "ALTER COLUMN qty TYPE $type", 0, $value);
}
$_->safe_psql('postgres', 'CREATE DOMAIN label AS text COLLATE "C"') for ($pub, $sub);
repair_enrollment('DOMAIN-02.existing', 'qty label COLLATE "default"', 'qty label',
	'column layout does not match', 'ALTER COLUMN qty TYPE label COLLATE "default"', 0, "'sample'");
repair_enrollment('ARRAY-02.existing', 'qty integer[]', 'qty integer[][]',
	'unsupported array declaration', 'ALTER COLUMN qty TYPE integer[]', 0, 'ARRAY[[1,2],[3,4]]');
for my $kind ('stored', 'virtual')
{
	my $column = 'qty int GENERATED ALWAYS AS';
	repair_enrollment("JOIN-05.$kind-formula", "$column (id * 2) $kind",
		"$column (id * 3) $kind", 'generated expression for column "qty"',
		'ALTER COLUMN qty SET EXPRESSION AS (id * 2)', 0);
}

# The unqualified migration relies on the publisher's search path alone.
$_->safe_psql('postgres', 'CREATE SCHEMA app; CREATE SCHEMA other') for ($pub, $sub);
for my $variant ('qualified-name', 'quoted-mixed-case', 'changed-search-path')
{
	my $table = $variant eq 'quoted-mixed-case' ? '"Order Details"' : 'orders';
	my $selected = $variant eq 'changed-search-path' ? $table : "app.$table";
	$_->safe_psql('postgres', qq{
CREATE TABLE other.$table (id int PRIMARY KEY);
INSERT INTO other.$table VALUES (9)}) for ($pub, $sub);
	$pub->safe_psql('postgres', qq{
SET search_path = app, other;
CREATE TABLE app.$table (id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE app.$table;
SELECT ddlsync.register_table('$selected');
ALTER TABLE $selected RENAME TO sold;
INSERT INTO app.sold VALUES (2)});
	$pub->wait_for_catchup('enroll');
	is($sub->safe_psql('postgres', qq{
SELECT to_regclass('app.$table') IS NULL, (SELECT id FROM app.sold),
       (SELECT id FROM other.$table)}), 't|2|9',
		"JOIN-09.$variant\@rename only the intended table is renamed");
	my $registered = q{SELECT count(*) FROM ddlsync.managed_tables WHERE relid='app.sold'::regclass};
	is($sub->safe_psql('postgres', $registered), '1', "JOIN-09.$variant\@registered rename keeps registration");
	$pub->safe_psql('postgres', 'DROP TABLE app.sold');
	$pub->wait_for_catchup('enroll');
	is($sub->safe_psql('postgres', "SELECT to_regclass('app.sold') IS NULL, id FROM other.$table"),
		't|9', "JOIN-09.$variant\@drop drop leaves the other schema untouched");
	$_->safe_psql('postgres', "DROP TABLE other.$table") for ($pub, $sub);
}

# A failed concurrent build leaves an invalid index. Recreating its SQL
# during bootstrap would enforce uniqueness only on the subscriber.
$pub->safe_psql('postgres', q{
CREATE TABLE products (id int PRIMARY KEY, code int);
INSERT INTO products VALUES (1,7),(2,7)});
my ($rc, undef, $err) = $pub->psql('postgres',
	'CREATE UNIQUE INDEX CONCURRENTLY code_key ON products(code)');
like($err, qr/could not create unique index/, 'duplicate codes prevent the concurrent build');
$pub->safe_psql('postgres', 'TRUNCATE products; ALTER PUBLICATION p_biz ADD TABLE products');
is($pub->safe_psql('postgres', q{
SELECT indisvalid FROM pg_index WHERE indexrelid='code_key'::regclass}),
	'f', 'JOIN-13.invalid-index@invalid the invalid index survives on the empty table');
my $register = "SELECT ddlsync.register_table('products')";
($rc, undef, $err) = $pub->psql('postgres', $register);
ok($rc && $err =~ /invalid index "code_key" on table "public.products"/,
	'JOIN-13.invalid-index@error registration names the invalid index') or BAIL_OUT($err);
is($pub->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM ddlsync.managed_tables WHERE relid='products'::regclass),
       (SELECT count(*) FROM ddlsync.ddl_channel WHERE table_name='products')}),
	'0|0', 'JOIN-13.invalid-index@unchanged no registration or channel event survives');
$pub->safe_psql('postgres', "DROP INDEX code_key; $register; INSERT INTO products VALUES (1,7),(2,7)");
$pub->wait_for_catchup('enroll');
is($sub->safe_psql('postgres', 'SELECT * FROM products ORDER BY id'), "1|7\n2|7",
	'JOIN-13.invalid-index@retry after cleanup both rows with the same code arrive');

$sub->stop;
$pub->stop;
done_testing();
