# Copyright (c) 2026, PostgreSQL Global Development Group

package t::DDLSync;
use strict;
use warnings FATAL => 'all';
use Exporter 'import';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More ();

our @EXPORT_OK = qw(node subscribe wait_ready wait_channel check_payment failover_standby);

sub node
{
	my ($name, $sql, @options) = @_;
	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->init(allows_streaming => 'logical', @options);
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_ddlsync'");
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
	$node->safe_psql('postgres', $sql) if defined $sql;
	return $node;
}

# Build the physical link before starting logical writers. Some tests
# deliberately delay slot synchronization until after enrollment.
sub failover_standby
{
	my ($pub, $sync) = @_;
	my $standby = PostgreSQL::Test::Cluster->new('standby');
	$pub->backup('base');
	$standby->init_from_backup($pub, 'base', has_streaming => 1);
	my $conn = $pub->connstr . ' dbname=postgres';
	$standby->append_conf('postgresql.conf', qq{
hot_standby_feedback = on
sync_replication_slots = $sync
primary_slot_name = 'physical'
primary_conninfo = '$conn'
});
	$pub->safe_psql('postgres', "SELECT pg_create_physical_replication_slot('physical')");
	$standby->start;
	# Keep the standby ahead of the logical subscriber. Suppress unrelated
	# transaction IDs while synchronizing the first slot snapshot.
	$pub->append_conf('postgresql.conf', q{
synchronized_standby_slots = 'physical'
autovacuum = off
});
	$pub->reload;
	$pub->poll_query_until('postgres',
		"SELECT current_setting('synchronized_standby_slots') = 'physical'")
	  or die 'physical slot not configured';
	return $standby;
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

# After ADD/SET PUBLICATION, the previous sender may still report catch-up.
sub wait_channel
{
	my ($pub, $sub, $name) = @_;
	wait_ready($pub, $sub, $name);
	$pub->poll_query_until('postgres', qq{
SELECT EXISTS (
    SELECT FROM pg_stat_replication r JOIN pg_stat_activity a USING (pid)
    WHERE r.application_name = '$name' AND r.state = 'streaming'
      AND a.query LIKE '%"p_ddl"%')})
	  or die "the new sender on $name did not start streaming p_ddl";
}

# The caller commits a unique payment after each migration. A disabled
# subscription should fail the test promptly instead of timing out.
sub check_payment
{
	my ($sub, $name, $marker, $label) = @_;
	my $payment = "SELECT count(*) FROM public.payments WHERE id = $marker";
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR ($payment) = 1
FROM pg_subscription WHERE subname = '$name'})
	  or die "timed out waiting for payment $marker on $name";
	Test::More::is($sub->safe_psql('postgres', $payment), '1', $label // "payment $marker arrived once")
	  or Test::More::BAIL_OUT("apply stopped on $name");
}

1;
