# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

sub encoded_node
{
	my ($name, $encoding) = @_;
	return node($name, undef,
		extra => ["--encoding=$encoding", '--locale=C']);
}

# Unicode escapes keep the test independent of the client's locale.
my $definition = q{(id int PRIMARY KEY, U&"caf\00E9" int,
                     doubled int GENERATED ALWAYS AS (U&"caf\00E9" * 2) STORED)};
for my $pair (['UTF8', 'LATIN1'], ['LATIN1', 'UTF8'], ['UTF8', 'UTF8'])
{
	my ($from, $to) = @$pair;
	my $tag = lc(join('_', @$pair));
	my $pair_id = lc(join('-', @$pair));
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
	is($pub->safe_psql('postgres', q{
SELECT count(*) FROM ddlsync.ddl_channel
WHERE op_type='register_table' AND ddl_sql LIKE 'EMPTY=_;SIGCHR=%'}),
		'3', "JOIN-10.framing\@$pair_id ASCII and multibyte signatures use character counts on $tag");
	my $name = q{U&"caf\00E9"};
	is($sub->safe_psql('postgres', "SELECT id,$name,doubled,qty FROM sales"), '1|4|8|7',
		"JOIN-10.$pair_id-new\@rows bootstraps a missing table");
	is($sub->safe_psql('postgres', "SELECT id,$name,doubled FROM existing ORDER BY id"),
		"1|3|6\n2|5|10", "JOIN-10.$pair_id-existing\@rows matches an existing generated expression");
	is($sub->safe_psql('postgres', 'SELECT * FROM other'), '9',
		"JOIN-10.framing\@$pair_id-next continues applying writes to other tables");

	# The multibyte column must remain addressable after an incremental rename.
	$pub->safe_psql('postgres', qq{
ALTER TABLE sales RENAME COLUMN $name TO price;
UPDATE sales SET price=5 WHERE id=1;
UPDATE existing SET $name=6 WHERE id=1;
DELETE FROM existing WHERE id=2});
	$pub->wait_for_catchup('sync');
	is($sub->safe_psql('postgres', 'SELECT id,price,doubled,qty FROM sales'), '1|5|10|7',
		"JOIN-10.$pair_id-new\@rename recalculates the generated value");
	is($sub->safe_psql('postgres', "SELECT id,$name,doubled FROM existing"), '1|6|12',
		"JOIN-10.$pair_id-existing\@dml updates and deletes by the original key");
	$sub->stop;
	$pub->stop;
}
done_testing();
