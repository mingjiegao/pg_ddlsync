# Copyright (c) 2026, PostgreSQL Global Development Group

# Compare each transaction with the same SQL on a native temporary table.
# Add reproducible runs with PG_DDLSYNC_SEEDS=42,123.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');
# Apply the timeout to individual queries across long batches of cases.
$_->set_query_timer_restart() for ($a, $b);
$a->query_safe(q{CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')}, verbose => 0);
# Only this session uses the native table, which shadows public.<name>.
$b->query_safe('SET pg_ddlsync.enabled = off', verbose => 0);

# Keep choices independent of Perl's global random state and hash order.
my $rng;
sub pick
{
	$rng = ($rng * 48271) % 2147483647;
	return $_[$rng % @_];
}

sub snapshot
{
	my ($session, $table) = @_;
	my $cols = $session->query_safe(qq{
SELECT attname, format_type(atttypid, atttypmod), attnotnull, pg_get_expr(adbin, adrelid)
FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = '$table'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum},
		verbose => 0);
	my $data = $session->query_safe("TABLE $table ORDER BY id", verbose => 0);
	my %rows = map { split /\|/, $_, 2 } split /\n/, $data;
	return ($cols, \%rows);
}

# Derive legal transitions from the reference catalog after commit or undo.
# Keep a non-key column to update and reuse only names that are free.
sub plan_change
{
	my ($table, $cols, $value) = @_;
	my (undef, @fields) = split /\n/, $cols;
	my ($col, $type, undef, $default) = split /\|/, pick(@fields), -1;
	my %live = map { (split /\|/)[0] => 1 } @fields;
	my @free = grep { !$live{$_} } qw(qty price tax cost);
	my @others = sort grep { $_ ne $col } keys %live;
	my $other = $type eq 'integer' ? 'bigint' : 'integer';
	my @actions = (
		['type', $col, "ALTER $col TYPE $other"],
		['reuse', $col, "DROP $col", "ADD $col $other DEFAULT $value"],
		['set-default', $col, "ALTER $col SET DEFAULT $value"]);
	push @actions, ['drop-default', $col, "ALTER $col DROP DEFAULT"] if length $default;
	push @actions, ['drop', pick(@others), "DROP $col"] if @others;
	if (@free)
	{
		my $name = pick(@free);
		push @actions, ['add', $name, "ADD $name $other DEFAULT $value"],
			['rename', $name, "RENAME $col TO $name"];
	}
	my ($action, $target, @changes) = @{pick(@actions)};
	return ($action, $target, map { "ALTER TABLE $table $_" } @changes);
}

# Name the first observation for each distinct behavior on each node.
# Further steps and optional seeds exercise it again with different data.
my %observed;
sub observation
{
	my ($key, $node, $description) = @_;
	my $name = "MIG-01.$key\@$node";
	return $observed{$name}++ ? $description : "$name $description";
}

# Seed 19 rolls back a rename. Seed 97 renames then reuses the old name.
my $marker = 0;
for my $seed (19, 97, split /,/, $ENV{PG_DDLSYNC_SEEDS} // '')
{
	die "invalid seed $seed" unless $seed =~ /^\d+$/ && $seed > 0 && $seed < 2147483647;
	$rng = $seed;
	my $table = "orders_$marker";
	my $definition = "$table (id int PRIMARY KEY, qty int DEFAULT 4, price bigint)";
	my $initial = "INSERT INTO $table VALUES (1,4,10),(2,5,20),(3,6,30)";
	$b->query_safe("CREATE TEMP TABLE $definition; $initial", verbose => 0);
	$a->query_safe("CREATE TABLE $definition; SELECT ddlsync.register_table('$table'); $initial",
		verbose => 0);
	my ($cols, $rows) = snapshot($b, "pg_temp.$table");
	my $victim = 3;
	for my $step (1 .. 16)
	{
		my $before = 2 * $step + 2;
		my $after = $before + 1;
		my $end = $step % 5 == 0 ? 'rollback' : $step % 4 == 0 ? 'savepoint' : 'commit';
		my @sql = ('BEGIN');
		if ($end eq 'savepoint')
		{
			my (undef, undef, @trial) = plan_change($table, $cols, 1000 + $step);
			push @sql, 'SAVEPOINT trial', @trial, "INSERT INTO $table(id) VALUES ($before)",
				'ROLLBACK TO trial';
		}
		my ($action, $target, @ddl) = plan_change($table, $cols, 100 + $step);
		push @sql, "INSERT INTO $table(id) VALUES ($before)", @ddl,
			"UPDATE $table SET $target = -$step WHERE id = 2",
			"INSERT INTO $table(id) VALUES ($after)", "DELETE FROM $table WHERE id = $victim",
			$end eq 'rollback' ? 'ROLLBACK' : 'COMMIT';
		my $label = "seed=$seed step=$step $action $end";
		note $label;
		for my $i (0 .. $#sql)
		{
			my $line = sprintf 'SQL %d: %s', $i + 1, $sql[$i];
			note $line;
			for my $side (['native', $b], ['publisher', $a])
			{
				eval { $side->[1]->query_safe($sql[$i], verbose => 0) };
				die "$label on $side->[0] $line\n$@" if $@;
			}
		}
		++$marker;
		$a->query_safe("INSERT INTO payments VALUES ($marker)", verbose => 0);
		check_payment($sub, 'sales', $marker, "payment $marker $label");
		($cols, $rows) = snapshot($b, "pg_temp.$table");
		for my $side (['pub', $a], ['sub', $b])
		{
			my ($node, $session) = @$side;
			my $where = "$label on $node";
			my ($schema, $actual) = snapshot($session, "public.$table");
			my $change = $end eq 'rollback' ? 'rollback' : $action;
			is($schema, $cols, observation($change, "$node-schema", "column order, types and defaults $where"));
			is($actual->{1}, $rows->{1}, observation('history', $node, "original row $where"));
			is($actual->{2}, $rows->{2}, observation('update', $node, "updated row $where"));
			is($actual->{$victim}, $rows->{$victim}, observation('delete', $node, "previous key $where"));
			is_deeply([@$actual{$before, $after}], [@$rows{$before, $after}],
				observation('insert', $node, "rows inserted before and after DDL $where"));
			is_deeply($actual, $rows, observation($end, "$node-rows", "all rows $where"));
		}
		$victim = $before unless $end eq 'rollback';
	}
}

# The primary key plus these bounds prove there is one payment per step.
my $payments = 'SELECT count(*), min(id), max(id) FROM payments';
is($a->query_safe($payments), "$marker|1|$marker", 'MIG-01.progress@pub all payments committed');
is($b->query_safe($payments), "$marker|1|$marker", 'MIG-01.progress@sub all payments arrived');

$_->quit for ($a, $b);
$_->stop for ($sub, $pub);
done_testing();
