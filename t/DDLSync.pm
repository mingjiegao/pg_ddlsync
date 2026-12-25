# Copyright (c) 2026, PostgreSQL Global Development Group

package t::DDLSync;
use strict;
use warnings FATAL => 'all';
use Exporter 'import';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More ();

our @EXPORT_OK = qw(node subscribe check_payment);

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

sub subscribe
{
	my ($pub, $sub, $name, $pubs, $options) = @_;
	$pubs //= 'p_ddl, p_biz';
	$options //= '';
	my $conn = $pub->connstr . ' dbname=postgres';
	$sub->safe_psql('postgres',
		"CREATE SUBSCRIPTION $name CONNECTION '$conn' PUBLICATION $pubs $options");
	$sub->wait_for_subscription_sync($pub, $name);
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
