# Copyright (c) 2026, PostgreSQL Global Development Group

# Cross the same expressions with every site that uses the local OID check.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE TABLE alpha(i int); CREATE TABLE beta(i int);
    CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub', 'CREATE TABLE beta(i int); CREATE TABLE alpha(i int)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');

# The last two fields give inputs for true and false. Ordering tests use the
# same names on both nodes and must return opposite answers before we start.
my $ab = "'alpha','beta'";
my $aa = "'alpha','alpha'";
my $cb = "'pg_class','beta'";
my @expressions = (
	['equal', 'a = b', $aa, $ab],
	['in', q{a IN ('alpha'::regclass,'beta'::regclass)}, $ab, $cb],
	['any', q{a = ANY(ARRAY['alpha'::regclass,b])}, $ab, $cb],
	['nullif', 'NULLIF(a,b) IS NOT NULL', $ab, $aa],
	['numeric', 'a::oid < b::oid', $ab],
	['least', 'least(a,b) = a', $ab],
	['array-lt', 'ARRAY[a] < ARRAY[b]', $ab],
	['array-sort', '(array_sort(ARRAY[a,b]))[1] = a', $ab]);
for my $e (@expressions)
{
	my ($name, $expr, $yes, $no) = @$e;
	my $rows = "(1,$yes)";
	$rows .= ",(2,$no)" if defined $no;
	my $q = "SELECT ($expr) FROM (SELECT id,a::regclass,b::regclass FROM
	    (VALUES $rows) AS v(id,a,b)) q ORDER BY id";
	is($a->query_safe($q), defined $no ? "t\nf" : 't', "$name on publisher");
	is($b->query_safe($q), defined $no ? "t\nf" : 'f', "$name on subscriber");
}

# Prepare all pre-existing tables before creating the subscription. The
# historical row passes CHECK on both sides even when object order differs.
my @cases;
for my $phase (qw(empty ready live))
{
	for my $site (qw(generated check expression predicate))
	{
		for my $e (@expressions)
		{
			my ($name, $expr, $yes, $no) = @$e;
			my $t = 'm' . (1 + @cases);
			my $create = "CREATE TABLE $t (id int PRIMARY KEY, a regclass, b regclass, grp int)";
			my ($row, $ddl) = @{
				{
					generated => [1, "ALTER TABLE $t ADD flag bool GENERATED ALWAYS AS ($expr) STORED"],
					check => [3, "ALTER TABLE $t ADD CONSTRAINT ck_$t CHECK (id=0 OR ($expr))"],
					expression => [5, "CREATE UNIQUE INDEX ix_$t ON $t (grp, ($expr))"],
					predicate => [7, "CREATE UNIQUE INDEX ix_$t ON $t (grp) WHERE $expr"]
				}->{$site}};
			my $case = sprintf('REF-%02d.%s-%s', $row + !defined($no), $phase, $name);
			my $seed = "INSERT INTO $t (id,a,b,grp) VALUES (0,$yes,8)";
			if ($phase eq 'ready')
			{
				$_->query_safe("$create; $ddl; $seed", verbose => 0) for ($a, $b);
			}
			push @cases, [$case, $phase, $site, $t, $create, $ddl, $seed, $yes, $no];
		}
	}
}
subscribe($pub, $sub, 'flow', undef, 'WITH (copy_data=false,disable_on_error=true)');
$a->query_safe(q{CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
$pub->wait_for_catchup('flow');

sub rejected
{
	my ($node, $sql, $pattern, $label) = @_;
	my ($rc, undef, $error) = $node->psql('postgres',
		"\\set VERBOSITY verbose\nBEGIN; $sql; ROLLBACK");
	ok($rc && $error =~ $pattern, $label) or diag($error);
}

my $marker = 0;
for my $c (@cases)
{
	my ($case, $phase, $site, $t, $create, $ddl, $seed, $yes, $no) = @$c;
	my $register = "SELECT ddlsync.register_table('$t')";
	if ($phase eq 'empty')
	{
		$a->query_safe("$create; $ddl", verbose => 0);
	}
	elsif ($phase eq 'live')
	{
		$a->query_safe("$create; $register; $seed", verbose => 0);
		$pub->wait_for_catchup('flow');
	}
	my $action = $phase eq 'live' ? $ddl : $register;
	++$marker;
	if (!defined $no)
	{
		my $snapshot = qq{SELECT (SELECT count(*) FROM payments),
		    (SELECT count(*) FROM ddlsync.ddl_channel),
		    (SELECT count(*) FROM ddlsync.managed_tables WHERE relid='$t'::regclass),
		    (SELECT count(*) FROM pg_attribute WHERE attrelid='$t'::regclass),
		    (SELECT count(*) FROM pg_constraint WHERE conrelid='$t'::regclass),
		    (SELECT count(*) FROM pg_index WHERE indrelid='$t'::regclass),
		    (SELECT count(*) FROM $t)};
		my $before = $a->query_safe($snapshot);
		rejected($pub, "INSERT INTO payments VALUES ($marker); $action",
			qr/0A000:.*node-local.*OID/, "$case\@error");
		is($a->query_safe($snapshot), $before, "$case\@unchanged");
		next;
	}

	$a->query_safe("BEGIN; INSERT INTO payments VALUES ($marker); $action; COMMIT");
	check_payment($sub, 'flow', $marker, "$case\@applied");
	my $rows = "(1,$yes,11)";
	$rows .= ",(2,$no,11)" unless $site eq 'check';
	++$marker;
	$a->query_safe("BEGIN; SELECT ddlsync.refresh_table('$t');
	    INSERT INTO $t (id,a,b,grp) VALUES $rows; INSERT INTO payments VALUES ($marker); COMMIT");
	check_payment($sub, 'flow', $marker, "$case\@refreshed");

	my @want;
	push @want, "0,$yes,8" unless $phase eq 'empty';
	push @want, "1,$yes,11";
	push @want, "2,$no,11" unless $site eq 'check';
	for (@want)
	{
		s/'//g;
		tr/,/|/;
	}
	for my $pair ([$pub, $a], [$sub, $b])
	{
		my ($node, $db) = @$pair;
		my $side = $node->name;
		is($db->query_safe("SELECT id,a,b,grp FROM $t ORDER BY id"),
			join("\n", @want), "$case\@rows-$side");
		is($db->query_safe("SELECT count(*) FROM ddlsync.managed_tables WHERE relid='$t'::regclass"),
			'1', "$case\@registered-$side");
		my $insert = "INSERT INTO $t (id,a,b,grp) VALUES";
		if ($site eq 'generated')
		{
			is($db->query_safe("SELECT flag FROM $t ORDER BY id"),
				$phase eq 'empty' ? "t\nf" : "t\nt\nf", "$case\@flags-$side");
		}
		elsif ($site eq 'check')
		{
			rejected($node, "$insert (3,$no,12)", qr/23514:.*ck_$t/, "$case\@check-$side");
		}
		else
		{
			rejected($node, "$insert (3,$yes,11)", qr/23505:.*ix_$t/, "$case\@unique-$side");
			# Duplicate false keys conflict only on the expression index.
			my $other = "$insert (4,$no,11)";
			if ($site eq 'expression')
			{
				rejected($node, $other, qr/23505:.*ix_$t/, "$case\@nonmatch-$side");
			}
			else
			{
				is($db->query_safe("BEGIN; $other RETURNING id; ROLLBACK"),
					'4', "$case\@nonmatch-$side");
			}
		}
	}
}
++$marker;
$a->query_safe("INSERT INTO payments VALUES ($marker)");
check_payment($sub, 'flow', $marker);
my $payments = 'SELECT id FROM payments ORDER BY id';
is($b->query_safe($payments), $a->query_safe($payments), 'no skipped or extra transactions');
$a->quit;
$b->quit;
$sub->stop;
$pub->stop;
done_testing();
