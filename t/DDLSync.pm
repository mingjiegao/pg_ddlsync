# Copyright (c) 2026, PostgreSQL Global Development Group

package t::DDLSync;
use strict;
use warnings FATAL => 'all';
use Exporter 'import';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More ();

our @EXPORT_OK = qw(node durable_node subscribe wait_ready wait_apply_lock check_payment);

sub node
{
	my ($name, $sql, %options) = @_;
	my $config = delete $options{config} // '';
	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->init(allows_streaming => 'logical', %options);
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_ddlsync'\n$config");
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
	$node->safe_psql('postgres', $sql) if defined $sql;
	return $node;
}

# PostgreSQL's TAP harness disables fsync by default. Crash tests must
# preserve committed WAL and the replication origin across immediate stops.
sub durable_node
{
	my ($name, $sql, $extra) = @_;
	return node($name, $sql, config => q{
fsync = on
full_page_writes = on
synchronous_commit = on
wal_retrieve_retry_interval = '200ms'
} . ($extra // ''));
}

sub subscribe
{
	my ($pub, $sub, $name, $pubs, $options) = @_;
	$pubs //= 'p_ddl, p_biz';
	$options //= '';
	my $conn = $pub->connstr . ' dbname=postgres';
	$sub->safe_psql('postgres',
		"CREATE SUBSCRIPTION $name CONNECTION '$conn' PUBLICATION $pubs $options");
	wait_ready($pub, $sub, $name);
}

# The core helper also accepts SYNCDONE. Registration needs READY.
sub wait_ready
{
	my ($pub, $sub, $name) = @_;
	$sub->wait_for_subscription_sync($pub, $name);
	$sub->poll_query_until('postgres', qq{
SELECT NOT EXISTS (SELECT FROM pg_subscription_rel r
JOIN pg_subscription s ON s.oid = r.srsubid
WHERE s.subname = '$name' AND r.srsubstate <> 'r')})
	  or die "initial sync on $name did not reach READY";
}

# Hold the blocking lock until shutdown so the apply worker cannot race
# past the intended statement between polling and stopping the server.
sub wait_apply_lock
{
	my ($sub, $name, $table) = @_;
	my $waiting = qq{
SELECT pid FROM pg_locks JOIN pg_stat_subscription USING (pid)
WHERE subname = '$name' AND worker_type = 'apply'
  AND relation = '$table'::regclass AND mode = 'AccessExclusiveLock' AND NOT granted};
	$sub->poll_query_until('postgres', "SELECT EXISTS ($waiting)")
	  or die "$name did not reach the lock on $table";
	return $sub->safe_psql('postgres', $waiting);
}

# The caller commits a unique payment after each migration. A disabled
# subscription should fail the test promptly instead of timing out.
sub check_payment
{
	my ($sub, $name, $marker) = @_;
	my $payment = "SELECT count(*) FROM public.payments WHERE id = $marker";
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR ($payment) = 1
FROM pg_subscription WHERE subname = '$name'})
	  or die "timed out waiting for payment $marker on $name";
	Test::More::is($sub->safe_psql('postgres', $payment), '1', "payment $marker arrived once")
	  or Test::More::BAIL_OUT("apply stopped on $name");
}

1;
