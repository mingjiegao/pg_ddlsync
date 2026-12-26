# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 's', undef, 'WITH (disable_on_error = true)');

# A failed apply should fail this test immediately instead of timing out.
sub wait_for_receipt
{
	my ($id, $label) = @_;
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR EXISTS (SELECT FROM receipts WHERE id = $id)
FROM pg_subscription WHERE subname = 's'})
	  or die 'timed out waiting for subsequent writes';
	is($sub->safe_psql('postgres', 'SELECT count(*) FROM receipts'), $id, $label)
	  or die 'apply failed';
}

$pub->safe_psql('postgres', q{
CREATE TABLE receipts (id int PRIMARY KEY, paid int, due int, CHECK (paid = due));
SELECT ddlsync.register_table('receipts');
INSERT INTO receipts VALUES (1, 10, 10);
});
my $add = 'ADD COLUMN doubled bigint GENERATED ALWAYS AS (qty * 2) STORED';
my $type = 'ALTER COLUMN qty TYPE bigint';
my $id = 1;
for my $table (qw(add_first type_first))
{
	my $case = $table eq 'add_first' ? 'MIX-01.add-first' : 'MIX-01.type-first';
	my $actions = $table eq 'add_first' ? "$add, $type" : "$type, $add";
	$pub->safe_psql('postgres', qq{
CREATE TABLE $table (id int PRIMARY KEY, qty int);
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1, 4);
});
	$pub->wait_for_catchup('s');
	my $columns = qq{
SELECT attname, format_type(atttypid, atttypmod), attgenerated, pg_get_expr(adbin, adrelid)
FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = '$table'::regclass AND attnum > 0 ORDER BY attnum};
	my $before = $pub->safe_psql('postgres', $columns);
	$pub->safe_psql('postgres', "BEGIN; ALTER TABLE $table $actions; ROLLBACK;");
	$pub->wait_for_catchup('s');
	is($sub->safe_psql('postgres', $columns), $before,
		"$case\@rollback rollback leaves both column definitions unchanged");

	++$id;
	$pub->safe_psql('postgres', qq{
BEGIN;
ALTER TABLE $table $actions;
INSERT INTO $table (id, qty) VALUES (2, 3000000000);
COMMIT;
INSERT INTO receipts VALUES ($id, 20, 20);
});
	wait_for_receipt($id, "$case\@receipt does not block later writes to another table");
	is($sub->safe_psql('postgres', $columns), $pub->safe_psql('postgres', $columns),
		"$case\@columns preserves column types and generation expression");
	is($sub->safe_psql('postgres', "SELECT * FROM $table ORDER BY id"),
		"1|4|8\n2|3000000000|6000000000", "$case\@rows computes old and new rows");
}

# An intermediate integer = text comparison would prevent rebuilding the CHECK.
$pub->safe_psql('postgres', q{
ALTER TABLE receipts ALTER COLUMN paid TYPE text, ALTER COLUMN due TYPE text;
INSERT INTO receipts VALUES (4, 'paid', 'paid');
});
wait_for_receipt(4, 'MIX-02.base@receipt apply continues after rebuilding a shared constraint');
is($sub->safe_psql('postgres', 'SELECT * FROM receipts ORDER BY id'),
	"1|10|10\n2|20|20\n3|20|20\n4|paid|paid",
	'MIX-02.base@rows columns used by the same check constraint change type together');

for my $node ($pub, $sub)
{
	my ($ret, $out, $err) =
	  $node->psql('postgres', "INSERT INTO receipts VALUES (5, 'paid', 'due')");
	like($err, qr/violates check constraint "receipts_check"/,
		'MIX-02.base@' . $node->name . ' enforces the rebuilt check');
}

$sub->stop;
$pub->stop;
done_testing();
