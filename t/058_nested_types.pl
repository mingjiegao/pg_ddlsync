# Copyright (c) 2026, PostgreSQL Global Development Group

# Array element order can change stored values despite identical column SQL.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use Test::More;
use t::DDLSync qw(node subscribe);

my $labels = q{CREATE TYPE stage AS ENUM ('draft','done','é:;')};
my $reversed = q{CREATE TYPE stage AS ENUM ('done','draft','é:;')};
my $a = node('pub', "$labels; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $b = node('sub', $reversed);
sub report { return "\\set table public.$_[0]\n\\i tools/schema.sql"; }
sub source { return $a->safe_psql('postgres', shift); }
sub target { return $b->safe_psql('postgres', shift); }

my $orders = q{CREATE TABLE orders (
    id int PRIMARY KEY, history stage[],
    advanced boolean GENERATED ALWAYS AS (history[2] > history[1]) STORED)};
source($orders);
target($orders);
my $schema = report('orders');
isnt(target($schema), source($schema), 'DEP-02.enum-array@report preflight detects reversed order');
like(target($schema), qr/"labels", .*done.*draft/, 'DEP-02.enum-array@labels report names the labels in local order');
my $write = q{INSERT INTO orders VALUES (1,'{draft,done}')};
my $value = 'SELECT advanced FROM orders';
is(source("BEGIN; $write; $value; ROLLBACK"), 't', 'DEP-02.enum-array@pub source comparison');
is(target("BEGIN; $write; $value; ROLLBACK"), 'f', 'DEP-02.enum-array@sub same expression has a different result');

# Check both reuse and auto-create. The queued registration must be retryable.
subscribe($a, $b, 'sales', undef, 'WITH (disable_on_error = true, copy_data = false)');
my $offset = -s $b->logfile;
source("BEGIN; SELECT ddlsync.register_table('orders'); $write; COMMIT");
for my $case ('existing', 'bootstrap')
{
	$b->poll_query_until('postgres', q{
SELECT NOT subenabled FROM pg_subscription WHERE subname='sales'})
	  or die 'expected registration to stop';
	like(slurp_file($b->logfile, $offset), qr/enum definitions do not match publisher/,
		"DEP-02.$case\@error registration stops before storing a divergent row");
	is(target('SELECT count(*) FROM ddlsync.managed_tables'), '0', "DEP-02.$case\@registry no registration");
	if ($case eq 'existing')
	{
		is(target('SELECT count(*) FROM orders'), '0', 'DEP-02.existing@rollback write rolled back');
		target('DROP TABLE orders');
	}
	else
	{
		is(target(q{SELECT to_regclass('orders')}), '', 'DEP-02.bootstrap@rollback bootstrap rolled back');
		target("DROP TYPE stage; $labels");
	}
	$offset = -s $b->logfile;
	target('ALTER SUBSCRIPTION sales ENABLE');
}
$a->wait_for_catchup('sales');
is(target($value), 't', 'DEP-02.bootstrap@retry repaired transaction applies once');
is(target($schema), source($schema), 'DEP-02.bootstrap@report repaired definitions match');

# Shared domain and composite dependencies must appear once per table.
my $nested = q{
CREATE FUNCTION allowed(int) RETURNS boolean LANGUAGE SQL IMMUTABLE RETURN $1 >= 0;
CREATE DOMAIN cost AS int DEFAULT 5 CHECK (allowed(VALUE));
CREATE TYPE item AS (price cost, states stage[]);
CREATE DOMAIN basket AS item[];
CREATE TABLE quotes (id int PRIMARY KEY, items basket, extra item[])};
source($nested);
target($nested);
my $quotes = report('quotes');
is(target($quotes), source($quotes), 'matching nested dependencies');
my @matches = target($quotes) =~ /"type public.stage", "labels"/g;
is(scalar @matches, 1, 'shared enum appears once');
target(q{
ALTER DOMAIN cost SET DEFAULT 7;
ALTER TYPE item ADD ATTRIBUTE memo text;
CREATE OR REPLACE FUNCTION allowed(int) RETURNS boolean LANGUAGE SQL IMMUTABLE RETURN $1 >= 1});
my $diff = target($quotes);
like($diff, qr/"type public.cost", "domain default", "7"/, 'DEP-02.domain@report nested default');
like($diff, qr/"type public.item", "fields", .*memo/, 'DEP-02.composite@report nested layout');
like($diff, qr/"function public.allowed\(integer\)", "definition", .*>= 1/,
	'DEP-02.function@report dependency of nested domain CHECK');
$b->stop;
$a->stop;
done_testing();
