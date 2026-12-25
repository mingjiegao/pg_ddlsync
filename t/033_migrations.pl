# Copyright (c) 2026, PostgreSQL Global Development Group

# Check visible effects of migrations under an ordinary table owner.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $types = q{CREATE TYPE stage AS ENUM ('draft', 'done'); CREATE ROLE reader;};
my $pub = node('pub', $types . 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub', $types);
subscribe($pub, $sub, 'migrations');

$pub->safe_psql('postgres', q{
CREATE ROLE owner_role;
CREATE TABLE orders (id int PRIMARY KEY, qty int, note text,
                     CONSTRAINT positive CHECK (qty > 0));
CREATE INDEX by_qty ON orders (qty);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1, 4, 'old');
});

my $owner = q{SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'orders'::regclass};
$pub->wait_for_catchup('migrations');
my $sub_owner = $sub->safe_psql('postgres', $owner);
$pub->safe_psql('postgres', 'ALTER TABLE orders OWNER TO owner_role');
$pub->wait_for_catchup('migrations');
is($pub->safe_psql('postgres', $owner), 'owner_role', 'MIX-13.owner changes on publisher');
is($sub->safe_psql('postgres', $owner), $sub_owner, 'MIX-13.owner stays local');

my $payment = 0;
sub advance
{
	my ($sql, $label) = @_;
	++$payment;
	$pub->safe_psql('postgres',
		"SET ROLE owner_role; $sql; RESET ROLE; INSERT INTO payments VALUES ($payment)");
	$pub->wait_for_catchup('migrations');
	is($sub->safe_psql('postgres', 'SELECT count(*) FROM payments'),
		$payment, "$label allows a later payment");
}

# Read all comments on every step so a write to the wrong object is visible.
my @objects = (
	['table', 'TABLE orders', "obj_description('orders'::regclass, 'pg_class')"],
	['column', 'COLUMN orders.qty', "col_description('orders'::regclass, 2)"],
	['index', 'INDEX by_qty', "obj_description('by_qty'::regclass, 'pg_class')"],
	['constraint', 'CONSTRAINT positive ON orders',
	 "obj_description(oid, 'pg_constraint')"]);
my $comments = 'SELECT ' . join(', ', map { $_->[2] } @objects)
  . " FROM pg_constraint WHERE conrelid = 'orders'::regclass AND conname = 'positive'";
my @expected = map { '' } @objects;
for my $value ('initial', 'updated', '')
{
	for my $i (0 .. $#objects)
	{
		my ($kind, $object) = @{ $objects[$i] };
		my $case = "MIX-06.$kind";
		$expected[$i] = $value ? "$kind $value" : '';
		my $literal = $value ? "'$expected[$i]'" : 'NULL';
		advance("COMMENT ON $object IS $literal", $case);
		is($sub->safe_psql('postgres', $comments), join('|', @expected),
			"$case sets $literal without touching adjacent comments");
	}
}

my $catalog = q{
SELECT attname, format_type(atttypid, atttypmod), pg_get_expr(adbin, adrelid)
FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = 'orders'::regclass AND attnum > 0 ORDER BY attnum};
my $before = $pub->safe_psql('postgres', $catalog);
my ($ret, $out, $err) = $pub->psql('postgres', q{
SET ROLE owner_role;
ALTER TABLE orders ADD COLUMN discount int DEFAULT 7,
    ALTER COLUMN qty TYPE bigint USING qty + 1});
like($err, qr/USING is not supported/, 'MIX-07.rejected-using diagnoses the conversion');
is($pub->safe_psql('postgres', $catalog), $before, 'the rejected ALTER adds no column');
$pub->wait_for_catchup('migrations');
is($sub->safe_psql('postgres', $catalog), $before, 'no part of the ALTER arrived');

advance('ALTER TABLE orders ADD COLUMN discount int DEFAULT 7, SET (fillfactor=80)',
	'MIX-07.local-option');
my $options = q{SELECT reloptions FROM pg_class WHERE oid = 'orders'::regclass};
is($pub->safe_psql('postgres', $options), '{fillfactor=80}', 'publisher set fillfactor');
is($sub->safe_psql('postgres', $options), '', 'subscriber keeps local storage settings');
is($sub->safe_psql('postgres', 'SELECT qty, discount FROM orders'), '4|7',
	'MIX-07.local-option preserves qty and backfills discount');

# Reuse the populated table. Compare historical, omitted, explicit and NULL
# values using each type's own equality.
my @fields = (
	['decimal', 'numeric(9,3)', '123.456', '-78.910'],
	['boolean', 'boolean', 'true', 'false'],
	['uuid', 'uuid', "'00000000-0000-4000-8000-000000000001'",
	 "'00000000-0000-4000-8000-000000000002'"],
	['jsonb', 'jsonb', q|'{"qty":1}'|, q|'{"tags":["a", null]}'|],
	['bytea', 'bytea', q|'\x00ff'|, q|'\x01ab'|],
	['array', 'integer[]', 'ARRAY[1,2]', 'ARRAY[3,NULL,5]'],
	['enum', 'stage', "'draft'", "'done'"],
	['interval', 'interval', "'2 days 3 hours'", "'-1 hour'"]);
my $add = join(', ', map { "ADD COLUMN v_$_->[0] $_->[1] DEFAULT $_->[2]" } @fields);
advance("ALTER TABLE orders $add", 'typed backfill');
is($sub->safe_psql('postgres', $catalog), $pub->safe_psql('postgres', $catalog),
	'types, modifiers and defaults match');
my $columns = join(', ', map { "v_$_->[0]" } @fields);
my $values = join(', ', map { $_->[3] } @fields);
my $nulls = join(', ', map { 'NULL' } @fields);
advance(qq{
INSERT INTO orders (id, qty) VALUES (2, 2);
INSERT INTO orders (id, qty, $columns) VALUES (3, 3, $values), (4, 4, $nulls)
}, 'typed writes');
for my $field (@fields)
{
	my ($name, $type, $default, $value) = @$field;
	my $query = qq{
SELECT id, v_$name IS NOT DISTINCT FROM
    CASE WHEN id IN (1, 2) THEN ($default)::$type WHEN id = 3 THEN ($value)::$type END
FROM orders ORDER BY id};
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', $query), "1|t\n2|t\n3|t\n4|t",
			"MIX-11.$name backfill, omitted, explicit and NULL values on " . $node->name);
	}
}

# An administrative operation changes the publisher alone. Save the
# subscriber's own baseline since local defaults can legitimately differ.
my $rows = 'SELECT * FROM orders ORDER BY id';
my $original = $pub->safe_psql('postgres', $rows);
my $definition = $pub->safe_psql('postgres', $catalog);
my $attr = "FROM pg_attribute WHERE attrelid = 'orders'::regclass AND attname = 'note'";
for my $op (
	['grants', 'GRANT SELECT ON orders TO reader',
	 "SELECT has_table_privilege('reader', 'orders', 'SELECT')"],
	['statistics', 'ALTER TABLE orders ALTER COLUMN note SET STATISTICS 250',
	 "SELECT attstattarget $attr"],
	['compression', 'ALTER TABLE orders ALTER COLUMN note SET COMPRESSION pglz',
	 "SELECT attcompression $attr"],
	['vacuum', 'VACUUM orders',
	 "SELECT vacuum_count FROM pg_stat_user_tables WHERE relid = 'orders'::regclass"],
	['reindex', 'REINDEX INDEX by_qty', "SELECT pg_relation_filenode('by_qty')"],
	['cluster', 'CLUSTER orders USING by_qty',
	 "SELECT indisclustered FROM pg_index WHERE indexrelid = 'by_qty'::regclass"])
{
	my ($key, $sql, $check) = @$op;
	my $case = "MIX-13.$key";
	my $old = $pub->safe_psql('postgres', $check);
	my $local = $sub->safe_psql('postgres', $check);
	advance($sql, $case);
	# Statistics can lag the completion of the manual VACUUM.
	if ($key eq 'vacuum')
	{
		$pub->poll_query_until('postgres', "SELECT ($check) > $old")
		  or die 'VACUUM did not update the publisher statistics';
	}
	isnt($pub->safe_psql('postgres', $check), $old, "$case takes effect on publisher");
	is($sub->safe_psql('postgres', $check), $local, "$case leaves subscriber unchanged");
}
for my $node ($pub, $sub)
{
	is($node->safe_psql('postgres', $catalog), $definition, 'business column definitions preserved');
	is($node->safe_psql('postgres', $rows), $original, 'business rows preserved');
}
advance("ALTER TABLE orders ADD COLUMN status text DEFAULT 'ok'", 'post-maintenance DDL');
is($sub->safe_psql('postgres', 'SELECT status FROM orders WHERE id = 1'), 'ok',
	'normal migrations continue under the new owner');

$sub->stop;
$pub->stop;
done_testing();
