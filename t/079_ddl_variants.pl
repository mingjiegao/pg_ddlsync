# Copyright (c) 2026, PostgreSQL Global Development Group

# Distinguish operations that share one PostgreSQL AlterTableType.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $a = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $b = node('sub');
subscribe($a, $b, 'flow', undef, 'WITH (disable_on_error=true)');
sub publish { return $a->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE items (id int PRIMARY KEY, x int DEFAULT 1, y int DEFAULT 2,
    z int DEFAULT 3, u int DEFAULT 4, v int DEFAULT 5, CONSTRAINT positive CHECK (x > 0));
SELECT ddlsync.register_table('items');
INSERT INTO items(id) VALUES (1);
INSERT INTO payments VALUES (1)});
check_payment($b, 'flow', 1);
my $before = publish('SELECT count(*) FROM ddlsync.ddl_channel');
my $snapshot = q{
SELECT count(*) FROM payments;
TABLE items;
SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid='items'::regclass ORDER BY conname;
SELECT attname,format_type(atttypid,atttypmod) FROM pg_attribute
    WHERE attrelid='items'::regclass AND attnum>0 AND NOT attisdropped ORDER BY attnum};
my $original = publish($snapshot);
for my $case (
	['drop-check', 'DROP CONSTRAINT positive, ALTER x TYPE bigint USING x+1'],
	['pair', 'ALTER x TYPE bigint USING x+1, ALTER y TYPE bigint USING y+1'],
	['drop-col', 'ALTER x TYPE bigint USING x+1, ALTER y TYPE bigint USING y+1, DROP COLUMN z'])
{
	my ($name, $change) = @$case;
	my ($rc, undef, $err) = $a->psql('postgres',
		"\\set VERBOSITY verbose\nBEGIN; INSERT INTO payments VALUES (2); ALTER TABLE items $change; ROLLBACK");
	ok($rc && $err =~ /0A000:.*TYPE .* USING is not supported/, "FORM-12.$name\@error") or diag($err);
	is(publish($snapshot), $original, "FORM-12.$name\@unchanged");
	is(publish('SELECT count(*) FROM ddlsync.ddl_channel'), $before, "FORM-12.$name\@events");
}
my ($rc, undef, $error) = $a->psql('postgres', q{
ALTER TABLE items ADD samples int[][][]});
ok($rc && $error =~ /unsupported array declaration.*samples/, 'FORM-13.rank@error rejects a three-dimensional declaration')
  or diag($error);
is(publish($snapshot), $original, 'FORM-13.rank@unchanged rejected declaration leaves no column');

# A one-dimensional declaration permits multi-dimensional values in PostgreSQL.
publish(q{
ALTER TABLE items ALTER x DROP DEFAULT, ALTER x SET DEFAULT 8;
INSERT INTO items(id) VALUES (2);
ALTER TABLE items ALTER x DROP DEFAULT, ALTER y DROP DEFAULT, ALTER z DROP DEFAULT,
    ALTER u DROP DEFAULT, ALTER v DROP DEFAULT;
ALTER TABLE items ADD samples int[];
INSERT INTO items(id,samples) VALUES (3,'{{{1,2},{3,4}}}');
INSERT INTO payments VALUES (2)});
check_payment($b, 'flow', 2);
for my $node ($a, $b)
{
	my $side = $node->name;
	is($node->safe_psql('postgres', q{SELECT attndims, array_ndims(samples)
FROM pg_attribute, items WHERE attrelid='items'::regclass AND attname='samples' AND id=3}),
		'1|3', "FORM-13.catalog-$side\@dimensions one declared dimension holds a three-dimensional value");
	is($node->safe_psql('postgres', 'TABLE items ORDER BY id'),
		"1|1|2|3|4|5|\n2|8|2|3|4|5|\n3||||||{{{1,2},{3,4}}}",
		"FORM-13.defaults-$side\@rows reset, clear five defaults and retain array values");
	is($node->safe_psql('postgres', q{SELECT count(*) FROM pg_attrdef WHERE adrelid='items'::regclass}),
		'0', "FORM-13.catalog-$side\@defaults defaults are absent");
}
$b->stop;
$a->stop;
done_testing();
