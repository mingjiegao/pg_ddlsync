# Copyright (c) 2026, PostgreSQL Global Development Group

# Registration must serialize with DDL on the same table.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sub_locks');

my $holder = $pub->background_psql('postgres');
my $ddl = $pub->background_psql('postgres');
my $holder_pid = $holder->query_safe('SELECT pg_backend_pid()');
my $ddl_pid = $ddl->query_safe('SELECT pg_backend_pid()');
my $blocked = "SELECT $holder_pid = ANY(pg_blocking_pids($ddl_pid))";

for my $level ('READ COMMITTED', 'REPEATABLE READ', 'SERIALIZABLE')
{
	my $table = $level eq 'READ COMMITTED' ? 'orders_rc'
	  : $level eq 'REPEATABLE READ' ? 'orders_rr' : 'orders_serial';
	$pub->safe_psql('postgres', "CREATE TABLE $table (id int PRIMARY KEY)");

	# Establish a snapshot before registration commits. Release the table
	# lock only once the ALTER has actually reached its lock wait.
	$holder->query_safe("BEGIN; SELECT ddlsync.register_table('$table')");
	$ddl->query_safe("BEGIN ISOLATION LEVEL $level; SELECT 1");
	$ddl->query_until(qr/starting/,
		"\\echo starting\nALTER TABLE $table ADD COLUMN amount int;\n");
	$pub->poll_query_until('postgres', $blocked)
	  or die "ALTER TABLE did not wait for registration under $level";
	$holder->query_safe('COMMIT');
	$ddl->query_safe('COMMIT');

	is($pub->safe_psql('postgres', qq{
SELECT count(*) FROM ddlsync.ddl_channel
WHERE table_name = '$table' AND op_type = 'ddl'}),
		'1', "$level emits exactly one DDL event after registration");
	$pub->wait_for_catchup('sub_locks');
	is($sub->safe_psql('postgres', qq{
SELECT attname FROM pg_attribute
WHERE attrelid = '$table'::regclass AND attnum > 0 ORDER BY attnum}),
		"id\namount", "$level replicates the added column");
}

# Both commit and rollback decide whether the waiting comment is replicated.
my $id = 0;
for my $op (qw(register unregister))
{
	for my $end (qw(commit abort))
	{
		my $case = "CON-01.$op-$end";
		my $table = join('_', $op, $end);
		$_->safe_psql('postgres', "CREATE TABLE $table (id int PRIMARY KEY)")
		  for ($pub, $sub);
		if ($op eq 'unregister')
		{
			$pub->safe_psql('postgres', "SELECT ddlsync.register_table('$table')");
			$pub->wait_for_catchup('sub_locks');
		}
		my $function = $op . '_table';
		$holder->query_safe("BEGIN; SELECT ddlsync.$function('$table')");
		$ddl->query_until(qr/starting/,
			"\\echo starting\nCOMMENT ON TABLE $table IS 'changed';\n");
		ok($pub->poll_query_until('postgres', $blocked), "$case\@wait comment waits for enrollment")
		  or die "$case comment did not wait for enrollment";
		$holder->query_safe($end);
		$ddl->query_safe('SELECT 1');
		$id++;
		$pub->safe_psql('postgres', "INSERT INTO orders_rc (id) VALUES ($id)");
		$pub->wait_for_catchup('sub_locks');
		is($sub->safe_psql('postgres', 'SELECT max(id) FROM orders_rc'), $id,
			"$case\@progress next unrelated write arrives");
		my $comment = "SELECT obj_description('$table'::regclass, 'pg_class')";
		is($pub->safe_psql('postgres', $comment), 'changed', "$case\@publisher comment finishes");
		my $managed = ($op eq 'register') == ($end eq 'commit');
		is($sub->safe_psql('postgres', $comment), $managed ? 'changed' : '',
			"$case\@subscriber final enrollment determines replay");
	}
}

# Exercise both outcomes while the first session still holds the ALTER lock.
for my $end (qw(commit abort))
{
	my $column = "during_$end";
	$holder->query_safe("BEGIN; ALTER TABLE orders_rc ADD COLUMN $column int");
	$ddl->query_safe("SET lock_timeout = '3s'; ALTER TABLE orders_rr ADD COLUMN $column int");
	$pub->wait_for_catchup('sub_locks');
	my $changes = qq{SELECT attrelid::regclass FROM pg_attribute
WHERE attname = '$column' ORDER BY attrelid::regclass::text};
	is($sub->safe_psql('postgres', $changes), 'orders_rr',
		"CON-03.$end-orders\@concurrent other migration finishes first");
	$holder->query_safe($end);
	$pub->wait_for_catchup('sub_locks');
	is($sub->safe_psql('postgres', $changes),
		$end eq 'commit' ? "orders_rc\norders_rr" : 'orders_rr',
		"CON-03.$end-orders\@outcome independent changes persist");
}

# An older snapshot must not leave a stale registry row on unregistration.
$pub->safe_psql('postgres', 'CREATE TABLE retired (id int PRIMARY KEY)');
$ddl->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1');
$holder->query_safe("SELECT ddlsync.register_table('retired')");
$ddl->query_safe("SELECT ddlsync.unregister_table('retired'); COMMIT");
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM ddlsync.managed_tables WHERE relid = 'retired'::regclass}),
	'0', 'unregistration removes a row committed after the transaction snapshot');

# Pause a CREATE INDEX inside standard_ProcessUtility. DDL on a different
# table must finish and emit its event while the index build is still paused.
$pub->safe_psql(
	'postgres', q{
CREATE FUNCTION pause_index() RETURNS event_trigger LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('application_name') = 'slow_index' THEN
        PERFORM pg_advisory_xact_lock(42);
    END IF;
END;
$$;
CREATE EVENT TRIGGER pause_index ON ddl_command_start
    WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION pause_index();
});
$holder->query_safe('BEGIN; SELECT pg_advisory_xact_lock(42)');
$ddl->query_safe("SET application_name = 'slow_index'");
$ddl->query_until(qr/starting/,
	"\\echo starting\nCREATE INDEX rc_idx ON orders_rc (id);\n");
$pub->poll_query_until('postgres', $blocked)
  or die 'CREATE INDEX did not reach the event trigger';
my ($ret, $out, $err) = $pub->psql(
	'postgres', q{
SET lock_timeout = '3s';
ALTER TABLE orders_rr ADD COLUMN note text;
});
is($ret, 0, 'unrelated ALTER TABLE finishes during CREATE INDEX') or diag $err;
# Two regular index builds can hold ShareLock at the same time. The slow
# build must not emit the other session's index when it resumes.
$pub->safe_psql('postgres',
	"SET lock_timeout = '3s'; CREATE INDEX amount_idx ON orders_rc (amount)");
$holder->query_safe('COMMIT');
$ddl->query_safe('SELECT 1');
$holder->quit;
$ddl->quit;

is($pub->safe_psql('postgres', q{
SELECT count(DISTINCT ddl_sql) FROM ddlsync.ddl_channel
WHERE table_name = 'orders_rc' AND ddl_sql LIKE 'CREATE INDEX%'}),
	'2', 'each session emits its own index definition')
  or BAIL_OUT('duplicate index replay would prevent catch-up');
$pub->wait_for_catchup('sub_locks');
is($sub->safe_psql('postgres', q{
SELECT to_regclass('rc_idx'), to_regclass('amount_idx'), attname FROM pg_attribute
WHERE attrelid = 'orders_rr'::regclass AND attname = 'note'}),
	'rc_idx|amount_idx|note', 'all concurrent DDL changes reach the subscriber');

$sub->stop;
$pub->stop;
done_testing();
