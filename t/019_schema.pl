# Copyright (c) 2026, PostgreSQL Global Development Group

# The schema report must be stable across OIDs and output settings.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node);
use Test::More;

my $left = node('left');
my $right = node('right', 'CREATE TABLE local_only(id int)');
my $report = '\i tools/schema.sql';
for my $n ($left, $right)
{
	$n->safe_psql('postgres', q{
CREATE PUBLICATION p_biz FOR ALL TABLES;
CREATE FUNCTION price(int) RETURNS int LANGUAGE sql IMMUTABLE RETURN $1 * 100;
CREATE TABLE invoice (
    id int PRIMARY KEY,
    qty int NOT NULL CHECK (qty > 0),
    label text COLLATE "C",
    due date DEFAULT DATE '2025-01-02',
    fee float8 DEFAULT 0.12345678912345,
    total int GENERATED ALWAYS AS (price(qty)) STORED
);
CREATE UNIQUE INDEX invoice_qty ON invoice(qty);
ALTER TABLE invoice REPLICA IDENTITY USING INDEX invoice_qty;
SET pg_ddlsync.require_ready_slot = off;
SELECT ddlsync.register_table('invoice');
});
}
my $expected = $left->safe_psql('postgres', $report);
my $actual = $right->safe_psql('postgres', q{
SET quote_all_identifiers = on;
SET DateStyle = 'SQL, DMY';
SET extra_float_digits = -8;
SET TimeZone = 'Asia/Shanghai';
} . $report);
is($actual, $expected, 'equivalent schemas have identical reports');
like($actual, qr/"constraint invoice_qty_check", "definition", "CHECK/,
	'constraint name and definition');
like($actual, qr/"index public.invoice_qty", "replica identity", "true"/,
	'index selected for replica identity');
like($actual, qr/"column label", "collation", .*C/, 'column collation');
like($actual, qr/"column qty", "not null", "true"/, 'column nullability');
like($actual, qr/"column fee", "default", .*0\.12345678912345/,
	'full floating point precision');

$right->safe_psql('postgres', q{
ALTER TABLE invoice ALTER COLUMN due SET DEFAULT DATE '2025-02-01';
ALTER TABLE invoice ALTER COLUMN total SET EXPRESSION AS (qty * 90);
});
$actual = $right->safe_psql('postgres', $report);
isnt($actual, $expected, 'definition drift changes the report');
like($actual, qr/"public.invoice", "column due", "default", .*2025-02-01/,
	'date mismatch is located by table, column and property');
like($actual, qr/"public.invoice", "column total", "generated stored", .*90/,
	'generated expression mismatch is visible');

$right->safe_psql('postgres', q{SELECT ddlsync.unregister_table('invoice')});
my $single = "\\set table public.invoice\n$report";
like($right->safe_psql('postgres', $single), qr/"not registered"/,
	'named target can be present but unregistered');
$right->safe_psql('postgres', 'DROP TABLE invoice');
like($right->safe_psql('postgres', $single), qr/"public.invoice", "table", "registration", "missing table"/,
	'named target can be absent');

$right->stop;
$left->stop;
done_testing();
