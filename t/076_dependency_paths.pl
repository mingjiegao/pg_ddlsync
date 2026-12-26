# Copyright (c) 2026, PostgreSQL Global Development Group

# An enum may be visible only through a CHECK on a domain reached by a column
# or by an index. A local table rule must not substitute for that dependency.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $a = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $b = node('sub');
sub source { return $a->safe_psql('postgres', shift); }
sub target { return $b->safe_psql('postgres', shift); }
subscribe($a, $b, 'sales', undef, 'WITH (disable_on_error=true)');
source(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
$a->wait_for_catchup('sales');

my $marker = 0;
sub blocked
{
	my ($key, $sql) = @_;
	my $offset = -s $b->logfile;
	++$marker;
	source("BEGIN; INSERT INTO payments VALUES ($marker); $sql; COMMIT");
	my $paid = "SELECT FROM payments WHERE id = $marker";
	$b->poll_query_until('postgres', qq{
SELECT NOT subenabled OR EXISTS ($paid) FROM pg_subscription WHERE subname='sales'})
	  or die 'no outcome for domain check';
	like(slurp_file($b->logfile, $offset), qr/enum definitions do not match publisher/,
		"DEP-05.$key stops on incompatible domain dependencies");
	is(target("SELECT EXISTS ($paid)"), 'f', "$key rolls back the earlier payment")
	  or BAIL_OUT('subscriber accepted incompatible domain dependencies');
}

sub resume
{
	target('ALTER SUBSCRIPTION sales ENABLE');
	check_payment($b, 'sales', $marker);
}

my $labels = q{CREATE TYPE step AS ENUM ('draft','done')};
my $reversed = q{CREATE TYPE step AS ENUM ('done','draft')};
my $check = q{CONSTRAINT allowed CHECK (VALUE < 10 OR 'draft'::step < 'done'::step)};
my $domain = "CREATE DOMAIN amount AS int $check";
my $table = 'CREATE TABLE items(id int PRIMARY KEY, qty amount)';
my $report = "\\set table public.items\n\\i tools/schema.sql";
source("$labels; $domain; $table");
target("$reversed; $domain; $table");
like(target($report), qr/"type public.step", "labels", .*done.*draft/,
	'DEP-05.report follows the domain CHECK to its enum');
isnt(target($report), source($report), 'identical domain SQL exposes different enum orders');
target('DROP TABLE items');
blocked('bootstrap', q{SELECT ddlsync.register_table('items')});
is(target(q{SELECT to_regclass('items') IS NULL}), 't', 'no partial bootstrap');
target("DROP DOMAIN amount; DROP TYPE step; $labels; $domain");
resume();
source('INSERT INTO items VALUES (1,42)');
$a->wait_for_catchup('sales');
is(target('TABLE items'), '1|42', 'DEP-05.write the repaired domain accepts the next write');

my $extend = q{ALTER TYPE step ADD VALUE 'review' BEFORE 'done'};
source($extend);
blocked('refresh', q{SELECT ddlsync.refresh_table('items')});
is(target('TABLE items'), '1|42', 'failed refresh preserves existing rows');
target($extend);
resume();
is(target($report), source($report), 'the corrected domain and labels agree');

# The same enum on a subscriber-only table CHECK must not mask its absence
# from the domain. Restore it and keep the additional local rule.
source('CREATE TABLE invoices(id int PRIMARY KEY, qty amount)');
target(q{
ALTER DOMAIN amount DROP CONSTRAINT allowed;
CREATE TABLE invoices(id int PRIMARY KEY, qty amount, CHECK ('draft'::step < 'done'::step))});
blocked('origin', q{SELECT ddlsync.register_table('invoices')});
target("ALTER DOMAIN amount ADD $check");
resume();

# Repeated paths through an array and composite reach one domain CHECK.
# Only its function result, not the composite fields, exposes the enum.
my $nested = q{
CREATE FUNCTION rank_of(int) RETURNS priority LANGUAGE SQL IMMUTABLE
    RETURN CASE WHEN $1 > 0 THEN 'high'::priority ELSE 'low'::priority END;
CREATE DOMAIN points AS int CHECK (VALUE = 0 OR rank_of(VALUE) > rank_of(0));
CREATE DOMAIN score AS points;
CREATE TYPE bundle AS (parts score[], total score)};
my $priority = q{CREATE TYPE priority AS ENUM ('low','high')};
source(qq{
$priority; $nested;
CREATE TABLE packages(id int PRIMARY KEY);
SELECT ddlsync.register_table('packages');
INSERT INTO packages VALUES (1)});
target("CREATE TYPE priority AS ENUM ('high','low'); $nested");
$a->wait_for_catchup('sales');
blocked('nested', 'ALTER TABLE packages ADD COLUMN contents bundle[]');
is(target('TABLE packages'), '1', 'the earlier layout and row survive');
is(source(q{SELECT count(*), sum(regexp_count(ddl_sql, 'priority'))
FROM ddlsync.ddl_channel WHERE table_name='packages' AND op_type='check_enums'}),
	'1|1', 'DEP-05.once shared paths emit one enum entry in one check');
target("DROP TYPE bundle; DROP DOMAIN score; DROP DOMAIN points; DROP FUNCTION rank_of(int);
    DROP TYPE priority; $priority; $nested");
resume();
source(q{INSERT INTO packages VALUES (2, ARRAY[ROW(ARRAY[3,4]::score[],7)::bundle])});
$a->wait_for_catchup('sales');
is(target('SELECT id,(contents[1]).total FROM packages ORDER BY id'), "1|\n2|7",
	'DEP-05.values nested domain values arrive after retry');

# This table reaches the domain only via its expression index.
my $add = q{ALTER TYPE priority ADD VALUE 'medium' BEFORE 'high'};
source(qq{
CREATE TABLE ratings(id int PRIMARY KEY, qty int);
SELECT ddlsync.register_table('ratings');
INSERT INTO ratings VALUES (1,0);
$add});
$a->wait_for_catchup('sales');
blocked('index', 'CREATE INDEX by_score ON ratings((qty::points))');
is(target(q{SELECT to_regclass('by_score') IS NULL}), 't', 'index creation rolled back');
target($add);
resume();
is(target(q{SELECT to_regclass('by_score')}), 'by_score', 'retry creates the expression index');

# A rule that exists only on B may introduce its own domain and enum.
target('CREATE TABLE totals(id int PRIMARY KEY, qty int CHECK (qty::points >= 0))');
source(q{
CREATE TABLE totals(id int PRIMARY KEY, qty int);
SELECT ddlsync.register_table('totals');
SELECT ddlsync.refresh_table('totals');
INSERT INTO totals VALUES (1,8)});
$a->wait_for_catchup('sales');
is(target('TABLE totals'), '1|8', 'DEP-05.local a subscriber-only rule remains optional');

$b->stop;
$a->stop;
done_testing();
