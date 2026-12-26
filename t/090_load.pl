# Copyright (c) 2026, PostgreSQL Global Development Group

# Run separately with PG_DDLSYNC_LOAD=1. Timing is observational.
use strict;
use warnings FATAL => 'all';
use Test::More;
use Time::HiRes qw(time usleep);
use IPC::Run;
use PostgreSQL::Test::Utils;
use t::DDLSync qw(node subscribe check_payment);

plan skip_all => 'set PG_DDLSYNC_LOAD=1 to run the P2 workloads'
  unless $ENV{PG_DDLSYNC_LOAD};

sub topology
{
	my ($name, $route) = @_;
	my $publication = 'CREATE PUBLICATION p_biz FOR ALL TABLES';
	my $payments = 'CREATE TABLE payments(id int PRIMARY KEY);';
	my $pub = node($name . '_a', qq{
CREATE ROLE owner LOGIN;
GRANT CREATE ON SCHEMA public TO owner;
$payments
$publication});

	# The default TAP cluster has just seven unreserved connections.
	if (defined $route)
	{
		$pub->append_conf('postgresql.conf', 'max_connections = 24');
		$pub->restart;
	}
	my $relay = ($route // '') eq 'cascade';
	my @dest;
	for my $suffix (defined $route ? qw(b c) : qw(b))
	{
		my $sub = node($name . '_' . $suffix, $payments . ($relay && !@dest ? $publication : ''));
		subscribe($relay && @dest ? $dest[0] : $pub, $sub, $sub->name, undef,
			'WITH (disable_on_error = true)');
		push @dest, $sub;
	}
	$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('payments');
INSERT INTO payments VALUES(0)});
	check_payment($_, $_->name, 0) for @dest;
	return ($pub, @dest);
}

sub drain
{
	my ($case, $start, $id, $pub, @dest) = @_;
	my $stop = time;
	$pub->safe_psql('postgres', "INSERT INTO payments VALUES($id)");
	check_payment($_, $_->name, $id) for @dest;
	diag(sprintf('%s writer %.3fs, catch-up including marker %.3fs',
		$case, $stop - $start, time() - $stop));
	for my $node (@dest)
	{
		my $site = substr($node->name, -1);
		is($node->safe_psql('postgres', q{
SELECT apply_error_count + sync_table_error_count + sync_seq_error_count
     + confl_insert_exists + confl_multiple_unique_conflicts
FROM pg_stat_subscription_stats}), '0', "$case\@errors-$site no apply errors or insert conflicts on " . $node->name);
	}
}

# Check the expected registration, primary key and optional extra column
# independently of the report from the source.
sub inventory
{
	my ($node, $case, $tables, $default) = @_;
	my $site = substr($node->name, -1);
	my $name = $tables == 1 ? "'orders'" : "'orders_' || i";
	my $column = defined $default
	  ? "a.attnotnull AND a.atttypid = 'integer'::regtype AND pg_get_expr(d.adbin,d.adrelid) = ($default)::text"
	  : 'a.attnum IS NULL';
	is($node->safe_psql('postgres', qq{
SELECT count(*), count(*) FILTER (WHERE relid='payments'::regclass) FROM ddlsync.managed_tables;
SELECT count(*) FROM generate_series(1,$tables) AS i
JOIN ddlsync.managed_tables m ON m.relid = to_regclass($name)
JOIN pg_index k ON k.indrelid=m.relid AND k.indisprimary AND k.indisvalid AND k.indkey='1'::int2vector
LEFT JOIN pg_attribute a ON a.attrelid=m.relid AND a.attname='fee'
LEFT JOIN pg_attrdef d ON d.adrelid=m.relid AND d.adnum=a.attnum
WHERE $column}), ($tables + 1) . "|1\n$tables", "$case\@inventory-$site registrations, keys and defaults on " . $node->name);
}

# Use one transaction per table in each phase. The variable default and
# quantities distinguish every table even if the key sets are identical.
{
	my $case = 'LOAD-01.base';
	my @nodes = topology('many');
	my $start = time;
	$nodes[0]->safe_psql('postgres', q{
SELECT format($sql$
    SET ROLE owner;
    CREATE TABLE orders_%1$s(id int PRIMARY KEY, qty int);
    RESET ROLE;
    SELECT ddlsync.register_table('orders_%1$s');
    INSERT INTO orders_%1$s SELECT id,id+%1$s FROM generate_series(1,20) id
$sql$, i) FROM generate_series(1,1000) i
\gexec
SET ROLE owner;
SELECT format($sql$
    ALTER TABLE orders_%1$s ADD COLUMN fee int NOT NULL DEFAULT %1$s;
    INSERT INTO orders_%1$s VALUES(21,21+%1$s,0)
$sql$, i) FROM generate_series(1,1000) i
\gexec
});
	drain($case, $start, 1, @nodes);
	for my $node (@nodes)
	{
		my $site = substr($node->name, -1);
		inventory($node, $case, 1000, 'i');
		is($node->safe_psql('postgres', q{
SELECT format($sql$
    SELECT 'orders_%1$s' FROM orders_%1$s
    HAVING count(*) <> 21 OR count(*) FILTER (
        WHERE id BETWEEN 1 AND 21 AND qty = id+%1$s
          AND fee = CASE WHEN id=21 THEN 0 ELSE %1$s END) <> 21
$sql$, i) FROM generate_series(1,1000) i
\gexec
}), '', "$case\@rows-$site all 21 rows in each table on " . $node->name);
	}
	$_->stop for reverse @nodes;
}

my $orders = q{
SET ROLE owner;
CREATE TABLE orders(id integer PRIMARY KEY, qty integer);
RESET ROLE;
SELECT ddlsync.register_table('orders')};

# A rollback leaves the empty registered table ready for the identical retry.
{
	my @nodes = topology('batch');
	$nodes[0]->safe_psql('postgres', $orders);
	for my $end (qw(rollback commit))
	{
		my $case = "LOAD-02.$end";
		my $commit = $end eq 'commit';
		my $start = time;
		$nodes[0]->safe_psql('postgres', qq{
SET ROLE owner;
BEGIN;
INSERT INTO orders SELECT i,2*i FROM generate_series(1,100000) i;
ALTER TABLE orders ADD COLUMN fee int NOT NULL DEFAULT 3;
INSERT INTO orders SELECT i,2*i,4 FROM generate_series(100001,200000) i;
$end});
		drain($case, $start, $commit ? 2 : 1, @nodes);
		for my $node (@nodes)
		{
			my $site = substr($node->name, -1);
			inventory($node, $case, 1, $commit ? 3 : undef);
			is($node->safe_psql('postgres', $commit ? q{
SELECT count(*), count(*) FILTER (WHERE id BETWEEN 1 AND 200000 AND qty=2*id
    AND fee=CASE WHEN id<=100000 THEN 3 ELSE 4 END) FROM orders}
				: 'SELECT count(*) FROM orders'), $commit ? '200000|200000' : '0',
				"$case\@rows-$site both batches on " . $node->name);
		}
	}
	$_->stop for reverse @nodes;
}

# Block all clients between inserts, without holding a lock on orders.
# After 1,000 rows per client, transfer the wait to the migration's table
# lock so every writer actually encounters the DDL.
my $script = PostgreSQL::Test::Utils::tempdir() . '/orders.sql';
append_to_file($script, q{
\set n :n + 1
\if :n = 1001
SELECT pg_advisory_xact_lock_shared(42);
\endif
\set id (:n - 1) * 8 + :client_id + 1
INSERT INTO orders(id,qty) VALUES(:id,2*:id);
});
for my $route (qw(fan-out cascade))
{
	my $case = "LOAD-03.$route";
	my @nodes = topology($route eq 'cascade' ? 'chain' : 'branch', $route);
	my $pub = $nodes[0];
	$pub->safe_psql('postgres', $orders);
	my $ddl = $pub->background_psql('postgres');
	$ddl->query_safe('SET ROLE owner; SELECT pg_advisory_lock(42)');
	my $start = time;
	my ($out, $err);
	my @cmd = ('pgbench', qw(-n -c 8 -j 2 -t 2500 -D n=0 -U owner -f), $script,
		$pub->connstr('postgres'));
	my $writers = IPC::Run::start(\@cmd, '>', \$out, '2>', \$err,
		IPC::Run::timeout($PostgreSQL::Test::Utils::timeout_default));
	my $wait = sub {
		my ($condition) = @_;
		my $waiting = "SELECT count(*)=8 FROM pg_locks WHERE NOT granted AND $condition";
		until ($pub->safe_psql('postgres', $waiting) eq 't')
		{
			$writers->pump_nb;
			die "pgbench exited before the migration: $err" unless $writers->pumpable;
			usleep(20_000);
		}
	};
	$wait->("locktype='advisory'");
	$ddl->query_safe('BEGIN; LOCK orders IN ACCESS EXCLUSIVE MODE; SELECT pg_advisory_unlock(42)');
	$wait->("relation='orders'::regclass");
	$ddl->query_safe(q{
ALTER TABLE orders ADD COLUMN fee int NOT NULL DEFAULT 3;
ALTER TABLE orders ALTER COLUMN fee SET DEFAULT 4;
CREATE INDEX by_qty ON orders(qty,id);
COMMIT});
	$ddl->quit;
	$writers->finish or die "pgbench failed: $err";
	drain($case, $start, 1, @nodes);
	like($out, qr/number of transactions actually processed: 20000\/20000/,
		"$case\@clients all eight clients finished");
	like($out, qr/number of failed transactions: 0 /, "$case\@errors no client errors");
	diag("$case $1") if $out =~ /(latency average = .+)/;
	for my $node (@nodes)
	{
		my $site = substr($node->name, -1);
		inventory($node, $case, 1, 4);
		is($node->safe_psql('postgres', q{
SELECT count(*), count(*) FILTER (WHERE id BETWEEN 1 AND 20000 AND qty=2*id
    AND fee=CASE WHEN id<=8000 THEN 3 ELSE 4 END) FROM orders;
SELECT pg_get_indexdef(indexrelid) FROM pg_index
WHERE indrelid='orders'::regclass AND indisvalid AND NOT indisprimary}),
			"20000|20000\nCREATE INDEX by_qty ON public.orders USING btree (qty, id)",
			"$case\@rows-$site keys, values and live index on " . $node->name);
	}
	$_->stop for reverse @nodes;
}

done_testing();
