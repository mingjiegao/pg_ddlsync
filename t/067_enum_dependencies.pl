# Copyright (c) 2026, PostgreSQL Global Development Group

# Same column SQL can give different stored values when enum order differs.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $priority = q{CREATE TYPE priority AS ENUM ('low','high')};
my $a = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $b = node('sub', $priority);
sub source { return $a->safe_psql('postgres', shift); }
sub target { return $b->safe_psql('postgres', shift); }
subscribe($a, $b, 'sales', undef, 'WITH (disable_on_error=true)');
source(q{
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
$a->wait_for_catchup('sales');

my $marker = 0;
my $pending;
sub blocked
{
	my ($case, $sql, $group) = @_;
	$group //= 'DEP-03';
	$pending = "$group.$case";
	my $offset = -s $b->logfile;
	++$marker;
	source("BEGIN; INSERT INTO payments VALUES ($marker); $sql; COMMIT");
	my $paid = "SELECT FROM payments WHERE id = $marker";
	$b->poll_query_until('postgres', qq{
SELECT NOT subenabled OR EXISTS ($paid) FROM pg_subscription WHERE subname = 'sales'})
	  or die 'no outcome for enum comparison';
	like(slurp_file($b->logfile, $offset), qr/enum definitions do not match publisher/,
		"$pending\@error enum mismatch stops replay");
	is(target("SELECT EXISTS ($paid)"), 'f', "$pending\@payment earlier write rolled back")
	  or BAIL_OUT('subscriber accepted incompatible enum order');
}

sub resume
{
	target('ALTER SUBSCRIPTION sales ENABLE');
	check_payment($b, 'sales', $marker, "$pending\@retry");
}

for my $case (qw(expression default range multirange))
{
	my $stage = "stage_$case";
	my $labels = "CREATE TYPE $stage AS ENUM ('draft','done')";
	my $reversed = "CREATE TYPE $stage AS ENUM ('done','draft')";
	my ($deps, $columns, $formula, $values);
	if ($case eq 'expression' || $case eq 'default')
	{
		# Create the types in opposite order to make OID sorting observable.
		$deps = '';
		$columns = '';
		$formula = "'done'::$stage > 'draft'::$stage";
		$values = '1';
		source($labels);
		if ($case eq 'expression')
		{
			$formula .= " AND 'high'::priority > 'low'::priority";
			source($priority);
		}
	}
	else
	{
		source($labels);
		my $type = "span_$case";
		$deps = "CREATE TYPE $type AS RANGE (subtype=$stage, multirange_type_name=set_$case);";
		$values = "1, '[done,done]', '[draft,draft]'";
		if ($case eq 'multirange')
		{
			$type = 'history';
			$deps .= "CREATE DOMAIN $type AS set_$case;";
			$values = "1, '{[done,done]}', '{[draft,draft]}'";
		}
		$columns = "current_span $type, prior_span $type,";
		$formula = 'lower(current_span) > lower(prior_span)';
	}
	my $table = "orders_$case";
	my $definition = $case eq 'default' ? "DEFAULT ($formula)"
	  : "GENERATED ALWAYS AS ($formula) STORED";
	my $create = "CREATE TABLE $table (id int PRIMARY KEY, $columns advanced boolean $definition)";
	my $write = "INSERT INTO $table VALUES ($values)";
	my $read = "SELECT advanced FROM $table";
	my $report = "\\set table public.$table\n\\i tools/schema.sql";
	source("$deps $create");
	target("$reversed; $deps $create");
	my $before = target($report);
	isnt($before, source($report), "DEP-03.$case\@report report detects enum order drift");
	like($before, qr/"type public\.$stage", "labels", .*done.*draft/,
		"DEP-03.$case\@labels report follows the enum dependency");
	is(source("BEGIN; $write; $read; ROLLBACK"), 't', "DEP-03.$case\@pub source comparison");
	is(target("BEGIN; $write; $read; ROLLBACK"), 'f', "DEP-03.$case\@sub target comparison");

	# Reuse existing expression tables. Bootstrap the range tables.
	my $existing = $case eq 'expression' || $case eq 'default';
	target("DROP TABLE $table") unless $existing;
	blocked($case, "SELECT ddlsync.register_table('$table'); $write");
	is(target("SELECT to_regclass('$table')"), $existing ? $table : '',
		"DEP-03.$case\@rollback failed registration preserves the initial table state");
	is(target("SELECT count(*) FROM ddlsync.managed_tables WHERE relid = to_regclass('$table')"),
		'0', "DEP-03.$case\@registry no registration");
	target("DROP TABLE $table") if $existing;
	target("DROP TYPE $stage CASCADE; $labels; $deps");
	target($create) if $existing;
	if ($case eq 'expression')
	{
		my $order = "SELECT '$stage'::regtype::oid < 'priority'::regtype::oid";
		isnt(source($order), target($order), 'DEP-03.expression@order types have opposite OID order');
	}
	resume();
	is(target($read), 't', "DEP-03.$case\@rows repaired registration applies the expected value once");
	is(target($report), source($report), "DEP-03.$case\@repair reports agree after repair");
}

# Refresh must recheck the nested type even on an already registered table.
my $add = q{ALTER TYPE stage_multirange ADD VALUE 'review' BEFORE 'done'};
source($add);
blocked('refresh', q{SELECT ddlsync.refresh_table('orders_multirange')});
is(target('SELECT count(*) FROM orders_multirange'), '1', 'DEP-03.refresh@rollback existing row survives rejection');
target($add);
resume();
source(q{INSERT INTO orders_multirange VALUES (2, '{[review,review]}', '{[done,done]}')});
$a->wait_for_catchup('sales');
is(target('SELECT advanced FROM orders_multirange ORDER BY id'), "t\nf",
	'DEP-03.refresh@rows repaired refresh allows writes with the new enum label');

# A multi-action ALTER must verify its final layout exactly once, including
# backfilled rows. A failed check rolls back earlier writes and every action.
my $labels = q{CREATE TYPE progress AS ENUM ('draft','done')};
source(qq{
$labels;
CREATE TABLE shipments (id int PRIMARY KEY);
SELECT ddlsync.register_table('shipments');
INSERT INTO shipments VALUES (1)});
$a->wait_for_catchup('sales');
target(q{CREATE TYPE progress AS ENUM ('done','draft')});
blocked('alter', q{
ALTER TABLE shipments
	ADD COLUMN history progress[] DEFAULT '{draft,done}',
	ADD COLUMN advanced boolean GENERATED ALWAYS AS (history[2] > history[1]) STORED;
INSERT INTO shipments(id) VALUES (2)});
is(target('TABLE shipments'), '1', 'DEP-03.alter@rollback all added columns and the new row rolled back');
is(source(q{SELECT count(*) FROM ddlsync.ddl_channel
	WHERE table_name='shipments' AND op_type='check_enums'}),
	'1', 'DEP-03.alter@events one enum check for the final layout');
target("DROP TYPE progress; $labels");
resume();
is(target('SELECT id, advanced FROM shipments ORDER BY id'), "1|t\n2|t",
	'DEP-03.alter@rows historical and inserted values agree after retry');

# The columns themselves have only built-in types.
source(q{
CREATE TABLE tickets (id int PRIMARY KEY, flag boolean GENERATED ALWAYS AS (id > 0) STORED);
SELECT ddlsync.register_table('tickets');
INSERT INTO tickets VALUES (1);
CREATE TYPE phase AS ENUM ('draft','done')});
$a->wait_for_catchup('sales');
target(q{CREATE TYPE phase AS ENUM ('done','draft')});
blocked('rewrite', q{ALTER TABLE tickets ALTER COLUMN flag SET EXPRESSION AS
	(id > 0 AND 'draft'::phase > 'done'::phase)});
is(target('TABLE tickets'), '1|t', 'DEP-03.rewrite@rollback original generated value survived failed rewrite');
target(q{DROP TYPE phase; CREATE TYPE phase AS ENUM ('draft','done')});
resume();
is(target('TABLE tickets'), '1|f', 'DEP-03.rewrite@rows corrected expression rewrites the historical row');

# The enum is visible only through a default, a function or an operator result.
for my $entry (['domain-default', 'bills'], ['function-result', 'tasks'], ['operator-result', 'jobs'])
{
	my ($case, $table) = @$entry;
	my $stage = "${table}_stage";
	my $labels = "CREATE TYPE $stage AS ENUM ('draft','done')";
	my ($deps, $column);
	if ($case eq 'domain-default')
	{
		$deps = "CREATE DOMAIN selected AS boolean DEFAULT ('done'::$stage > 'draft'::$stage)";
		$column = 'flag selected';
	}
	elsif ($case eq 'function-result')
	{
		$deps = qq{CREATE FUNCTION first_stage() RETURNS $stage LANGUAGE sql IMMUTABLE RETURN 'draft'::$stage;
		    CREATE FUNCTION last_stage() RETURNS $stage LANGUAGE sql IMMUTABLE RETURN 'done'::$stage};
		$column = 'flag boolean GENERATED ALWAYS AS (last_stage() > first_stage()) STORED';
	}
	else
	{
		$deps = qq{CREATE FUNCTION step(int, int) RETURNS $stage LANGUAGE sql IMMUTABLE
		    RETURN CASE WHEN \$1 = \$2 THEN 'draft'::$stage ELSE 'done'::$stage END;
		    CREATE OPERATOR public.## (LEFTARG=int, RIGHTARG=int, FUNCTION=step)};
		$column = 'flag boolean GENERATED ALWAYS AS ((1 OPERATOR(public.##) 2) >
		    (1 OPERATOR(public.##) 1)) STORED';
	}
	source(qq{
$labels; $deps;
CREATE TABLE $table (id int PRIMARY KEY);
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1)});
	$a->wait_for_catchup('sales');
	target("CREATE TYPE $stage AS ENUM ('done','draft'); $deps; CREATE TABLE preview ($column)");
	my $report = "\\set table public.preview\n\\i tools/schema.sql";
	like(target($report), qr/"type public\.$stage", "labels", .*done.*draft/,
		"DEP-03.$case\@labels report identifies reversed labels before migration");
	target('DROP TABLE preview');
	blocked($case, "ALTER TABLE $table ADD COLUMN $column; INSERT INTO $table (id) VALUES (2)");
	is(target("TABLE $table"), '1', "DEP-03.$case\@rollback backfill and insert rolled back");
	target('DROP DOMAIN selected') if $case eq 'domain-default';
	target("DROP TYPE $stage CASCADE; $labels; $deps");
	resume();
	is(target("SELECT id, flag FROM $table ORDER BY id"), "1|t\n2|t",
		"DEP-03.$case\@rows repaired backfill and insert agree");
}

# Only the operator result exposes this enum. Reversing its order swaps
# which tag satisfies the CHECK or enters the partial unique index.
for my $case (qw(bootstrap check index key))
{
	my $schema = "rule_$case";
	my $table = "rows_$case";
	my $labels = "CREATE TYPE $schema.stage AS ENUM ('draft','done')";
	my $deps = qq{
CREATE FUNCTION $schema.step(int, int) RETURNS $schema.stage LANGUAGE sql IMMUTABLE
    RETURN CASE WHEN \$1 = \$2 THEN 'draft'::$schema.stage ELSE 'done'::$schema.stage END;
CREATE OPERATOR $schema.## (LEFTARG=int, RIGHTARG=int, FUNCTION=$schema.step)};
	my $test = "(tag OPERATOR($schema.##) 1) > (tag OPERATOR($schema.##) 2)";
	my $create = "CREATE TABLE $table (id int PRIMARY KEY, tag int)";
	my $register = "SELECT ddlsync.register_table('$table')";
	my $ddl = $case eq 'index'
	  ? "CREATE UNIQUE INDEX tag_key ON $table(tag) WHERE $test"
	  : $case eq 'key' ? "CREATE INDEX tag_expression ON $table (($test))"
	  : "ALTER TABLE $table ADD CONSTRAINT accepted CHECK (tag = 0 OR $test)";
	source("CREATE SCHEMA $schema; $labels; $deps; $create; $ddl");
	target(qq{CREATE SCHEMA $schema; CREATE TYPE $schema.stage AS ENUM ('done','draft');
	    $deps; $create; $ddl});
	my $report = "\\set table public.$table\n\\i tools/schema.sql";
	my $preview = target($report);
	like($preview, qr/"type $schema\.stage", "labels", .*done.*draft/,
		"DEP-04.$case\@labels report follows the operator return type");
	isnt($preview, source($report), "DEP-04.$case\@report report exposes reversed labels");
	target("DROP TABLE $table");
	if ($case ne 'bootstrap')
	{
		source("DROP TABLE $table; $create; $register; INSERT INTO $table VALUES (0,0)");
		$a->wait_for_catchup('sales');
	}
	my $before = target($report);
	my $change = $case eq 'bootstrap' ? $register : $ddl;
	my $rows = $case eq 'index' ? '(1,1),(2,1),(3,2)' : '(1,2)';
	blocked($case, "$change; INSERT INTO $table VALUES $rows", 'DEP-04');
	is(target($report), $before, "DEP-04.$case\@rollback schema rolled back");
	target("DROP TYPE $schema.stage CASCADE; $labels; $deps");
	resume();
	is(target($report), source($report), "DEP-04.$case\@repair definitions agree after repair");
	my $read = "SELECT * FROM $table ORDER BY id";
	is(target($read), source($read), "DEP-04.$case\@rows retry preserves all rows");
}

# Existing subscribers may enforce additional local rules.
source('CREATE TABLE extras (id int PRIMARY KEY)');
target(q{
CREATE TYPE local_stage AS ENUM ('draft','done');
CREATE TABLE extras (id int PRIMARY KEY, CHECK ('done'::local_stage > 'draft'::local_stage));
CREATE INDEX extra_idx ON extras(id) WHERE 'done'::local_stage > 'draft'::local_stage});
++$marker;
source(qq{
SELECT ddlsync.register_table('extras');
SELECT ddlsync.refresh_table('extras');
ALTER TABLE extras ADD COLUMN rank priority DEFAULT 'low';
INSERT INTO extras(id) VALUES (1);
INSERT INTO payments VALUES ($marker)});
check_payment($b, 'sales', $marker, 'DEP-04.local@payment');
is(target(q{SELECT to_regclass('extra_idx') IS NOT NULL, count(*) FROM pg_constraint
WHERE conrelid='extras'::regclass AND contype='c'}), 't|1', 'DEP-04.local@rules extra index and CHECK survive');
is(target('TABLE extras'), '1|low', 'DEP-04.local@rows extra subscriber rules do not block replay');

# A local CHECK must not satisfy a missing column default dependency.
my $formula = q{'low'::priority < 'high'::priority};
source("CREATE TABLE required (id int PRIMARY KEY, flag bool DEFAULT ($formula))");
target("CREATE TABLE required (id int PRIMARY KEY, flag bool DEFAULT true, CHECK ($formula))");
blocked('origin', "SELECT ddlsync.register_table('required')", 'DEP-04');
target("ALTER TABLE required ALTER flag SET DEFAULT ($formula)");
resume();
source('INSERT INTO required(id) VALUES (1)');
$a->wait_for_catchup('sales');
is(target('TABLE required'), '1|t', 'DEP-04.origin@rows shared enum remains a column dependency');

$b->stop;
$a->stop;
done_testing();
