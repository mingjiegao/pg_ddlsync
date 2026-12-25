# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(subscribe);
use Test::More;

sub encoded_node
{
	my ($name, $encoding) = @_;
	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->init(allows_streaming => 'logical',
		extra => ["--encoding=$encoding", '--locale=C']);
	$node->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
	return $node;
}

# Unicode escapes keep the test independent of the client's locale.
my $definition = q{(id int PRIMARY KEY, U&"caf\00E9" int,
                     doubled int GENERATED ALWAYS AS (U&"caf\00E9" * 2) STORED)};
for my $pair (['UTF8', 'LATIN1'], ['LATIN1', 'UTF8'], ['UTF8', 'UTF8'])
{
	my ($from, $to) = @$pair;
	my $tag = lc(join('_', @$pair));
	my $pub = encoded_node("p_$tag", $from);
	my $sub = encoded_node("s_$tag", $to);
	$_->safe_psql('postgres', "CREATE TABLE existing $definition") for ($pub, $sub);
	$pub->safe_psql('postgres', q{
CREATE PUBLICATION p_biz FOR ALL TABLES;
INSERT INTO existing VALUES (1, 3)});
	subscribe($pub, $sub, 'sync', undef, 'WITH (disable_on_error=true)');
	$pub->safe_psql('postgres', "CREATE TABLE sales $definition");
	$pub->safe_psql('postgres', q{
CREATE TABLE other(id int PRIMARY KEY);
SELECT ddlsync.register_table('other');
SELECT ddlsync.register_table('sales');
SELECT ddlsync.register_table('existing');
ALTER TABLE sales ADD COLUMN qty int DEFAULT 7;
INSERT INTO sales VALUES (1, 4);
INSERT INTO existing VALUES (2, 5);
INSERT INTO other VALUES (9)});
	$pub->wait_for_catchup('sync');
	my $pair_id = lc(join('-', @$pair));
	my $name = q{U&"caf\00E9"};
	is($sub->safe_psql('postgres', "SELECT id,$name,doubled,qty FROM sales"), '1|4|8|7',
		($from eq $to ? $tag : "JOIN-10.$pair_id-new") . ' bootstraps a missing table');
	is($sub->safe_psql('postgres', "SELECT id,$name,doubled FROM existing ORDER BY id"),
		"1|3|6\n2|5|10", "JOIN-10.$pair_id-existing matches an existing generated expression");
	is($sub->safe_psql('postgres', 'SELECT * FROM other'), '9',
		"$tag continues applying writes to other tables");
	$sub->stop;
	$pub->stop;
}
done_testing();
