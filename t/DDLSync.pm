# Copyright (c) 2026, PostgreSQL Global Development Group

package t::DDLSync;
use strict;
use warnings FATAL => 'all';
use Exporter 'import';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;

our @EXPORT_OK = qw(node subscribe);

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

1;
