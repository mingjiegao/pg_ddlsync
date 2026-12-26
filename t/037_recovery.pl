# Copyright (c) 2026, PostgreSQL Global Development Group

# A retained stream can replay a committed migration. An acknowledged gap
# needs reconciliation, and a missing or invalid slot needs a fresh copy.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use Test::More;
use t::DDLSync qw(subscribe);

my $pub = PostgreSQL::Test::Cluster->new('pub');
my $sub = PostgreSQL::Test::Cluster->new('sub');
for my $node ($pub, $sub)
{
	$node->init(allows_streaming => 'logical', extra => ['--wal-segsize=1']);
	$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_ddlsync'
wal_retrieve_retry_interval = '200ms'
fsync = on
full_page_writes = on
synchronous_commit = on
});
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
}

sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }
sub catch_up { $pub->wait_for_catchup('recover'); }
sub connect_target
{
	subscribe($pub, $sub, 'recover', undef, 'WITH (synchronous_commit = on)');
}

publish('CREATE PUBLICATION p_biz FOR ALL TABLES');
connect_target();

my $change = 'ALTER TABLE orders ALTER COLUMN qty SET DEFAULT 42';
my $pending = qq{
BEGIN;
$change;
INSERT INTO orders (id) VALUES (2);
UPDATE payments SET amount = amount + 1 WHERE id = 1;};
my $migration = "$pending COMMIT;";
# The expression is constant. Pass zero to avoid locking orders while
# the uncommitted migration on the subscriber holds its exclusive lock.
my $default = q{SELECT pg_get_expr(adbin, 0) FROM pg_attrdef
WHERE adrelid = 'orders'::regclass AND adnum = 2};
my $data = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
my $errors = q{SELECT apply_error_count, sync_table_error_count, confl_update_missing
FROM pg_stat_subscription_stats WHERE subname = 'recover'};

sub setup
{
	my ($case) = @_;
	publish(q{
CREATE TABLE orders (id int PRIMARY KEY, qty int DEFAULT 8);
CREATE TABLE payments (id int PRIMARY KEY, amount int);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders (id) VALUES (1);
INSERT INTO payments VALUES (1, 10)});
	catch_up();
	is(target($data), "1|8\n1|10", "$case\@initial starts with the original rows");
	return target($errors);
}

sub verify_recovery
{
	my ($case, $expected_errors) = @_;
	catch_up();
	my $reconnected = target($errors);
	if (defined $expected_errors)
	{
		is($reconnected, $expected_errors, "$case\@errors no unexpected apply errors or missing updates");
	}
	else
	{
		# A broken connection can increment the cumulative apply count.
		# Only compare that counter once the publisher has reconnected.
		like($reconnected, qr/^\d+\|0\|0$/, "$case\@errors no sync errors or missing updates");
	}
	is(target($default), '42', "$case\@default preserves the new default");
	is(target($data), "1|8\n2|42\n1|11", "$case\@recovered restores one insert and one update");
	is(target('SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1'),
		"orders\npayments", "$case\@registry preserves both registrations");
	publish(q{
ALTER TABLE orders ADD COLUMN discount int DEFAULT 5;
INSERT INTO orders (id, discount) VALUES (3, 7);
INSERT INTO payments VALUES (2, 20)});
	catch_up();
	is(target($data), "1|8|5\n2|42|5\n3|42|7\n1|11\n2|20",
		"$case\@next delivers fresh DDL and independent payments");
	is(target($data), publish($data), "$case\@rows matches both source tables");
	is(target($errors), $reconnected, "$case\@progress has no further apply errors or conflicts");
	publish('DROP TABLE orders; DROP TABLE payments');
	catch_up();
}

# Disconnect before the transaction commits. The source retains its WAL.
my $before_disconnect = setup('REC-02.disconnect');
my $writer = $pub->background_psql('postgres');
$writer->query_safe($pending);
$sub->stop;
$writer->query_safe('COMMIT');
$writer->quit;
$sub->start;
verify_recovery('REC-02.disconnect', $before_disconnect);

# Stop between replaying the DDL and finishing the very same transaction.
for my $variant (qw(subscriber-crash-during-apply publisher-restart-after-commit))
{
	my $case = "REC-02.$variant";
	my $expected_errors = setup($case);
	target('CHECKPOINT');
	my $reader = $sub->background_psql('postgres');
	$reader->query_safe('BEGIN; SELECT * FROM payments WHERE id = 1 FOR UPDATE');
	my $pid = $reader->query_safe('SELECT pg_backend_pid()');
	publish($migration);
	$sub->poll_query_until('postgres', qq{
SELECT EXISTS (
    SELECT FROM pg_locks l JOIN pg_stat_subscription s USING (pid)
    WHERE s.subname = 'recover' AND l.relation = 'orders'::regclass
      AND l.mode = 'AccessExclusiveLock' AND l.granted
      AND $pid = ANY(pg_blocking_pids(l.pid)))})
	  or die "$case could not interrupt apply";
	is(target("SET lock_timeout TO '3s'; $default"), '8', "$case\@pending-schema pending DDL is invisible");
	is(target('SELECT amount FROM payments'), '10', "$case\@pending-update pending update is invisible");
	if ($variant eq 'subscriber-crash-during-apply')
	{
		$sub->stop('immediate');
		eval { $reader->quit; };    # The crash closed this connection.
		$sub->start;
	}
	else
	{
		$pub->stop('immediate');
		$pub->start;
		$reader->query_safe('COMMIT');
		$reader->quit;
		$expected_errors = undef;
	}
	verify_recovery($case, $expected_errors);
}

# Simulate a migration performed with capture off. Native replication still
# carries the value 42, hiding the missing DEFAULT on the destination.
my $before_drift = setup('REC-03.acknowledged-drift');
publish("SET pg_ddlsync.enabled = off; $migration");
catch_up();
is(target($data), publish($data), 'REC-03.acknowledged-drift@before rows match despite the missed migration');
target('ALTER SUBSCRIPTION recover REFRESH PUBLICATION');
publish("SELECT ddlsync.refresh_table('orders')");
catch_up();
is(target($default), '8', 'REC-03.acknowledged-drift@refresh neither membership nor registration refresh repairs prior drift');
target("SET pg_ddlsync.allow_subscriber_ddl = on; $change");
verify_recovery('REC-03.acknowledged-drift', $before_drift);

for my $variant (qw(missing-slot lost-wal))
{
	my $case = "REC-03.$variant";
	setup($case);
	target('ALTER SUBSCRIPTION recover DISABLE');
	$pub->poll_query_until('postgres',
		"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'recover'")
	  or die 'slot still active';
	publish($migration);
	if ($variant eq 'missing-slot')
	{
		publish("SELECT pg_drop_replication_slot('recover')");
		is(publish("SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'recover'"),
			'0', "$case\@slot confirms the slot is gone");
	}
	else
	{
		$pub->append_conf('postgresql.conf', 'max_slot_wal_keep_size = 0');
		$pub->reload;
		$pub->poll_query_until('postgres',
			"SELECT setting = '0' FROM pg_settings WHERE name = 'max_slot_wal_keep_size'")
		  or die 'WAL retention limit did not reload';
		$pub->advance_wal(3);
		publish('CHECKPOINT');
		is(publish(q{SELECT wal_status, invalidation_reason
FROM pg_replication_slots WHERE slot_name = 'recover'}),
			'lost|wal_removed', "$case\@slot checkpoints away the required WAL");
		$pub->adjust_conf('postgresql.conf', 'max_slot_wal_keep_size', undef);
		$pub->reload;
		publish("SELECT pg_drop_replication_slot('recover')");
	}
	is(target($data), "1|8\n1|10", "$case\@behind leaves the subscriber behind");

	# With writes paused, detach the unusable slot. Reconcile the schema,
	# empty the disposable target, and let native initial sync copy all rows.
	target('ALTER SUBSCRIPTION recover SET (slot_name = NONE)');
	target('DROP SUBSCRIPTION recover');
	target("$change; TRUNCATE orders, payments");
	connect_target();
	verify_recovery($case, '0|0|0');
}

$sub->stop;
$pub->stop;
done_testing();
