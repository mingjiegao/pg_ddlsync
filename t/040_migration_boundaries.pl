# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

# C and pg_unicode_fast lowercase the same accented capital differently.
my @init = (extra => ['--encoding=UTF8', '--locale=C']);
my $domain = 'CREATE DOMAIN product_name AS text COLLATE pg_catalog.pg_unicode_fast';
my $pub = node('pub', "$domain; CREATE PUBLICATION p_biz FOR ALL TABLES", @init);
my $sub = node('sub', $domain, @init);
subscribe($pub, $sub, 'migrate');

sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
my $marker = 0;
sub progress
{
	++$marker;
	publish("INSERT INTO payments VALUES ($marker)");
	$pub->wait_for_catchup('migrate');
	is(target("SELECT count(*) FROM payments WHERE id=$marker"), '1',
		"independent payment $marker arrived once");
}

my $first = q{U&'\00C9t\00E9'};
my $second = q{U&'\00C9TOILE'};
for my $path (qw(register add convert inherit))
{
	my $table = "products_$path";
	my $id = "DOMAIN-01.$path";
	my $type = $path eq 'inherit' ? 'product_name' : 'product_name COLLATE "default"';
	my $columns = $path eq 'add' ? '' : $path eq 'convert' ? ', name text' : ", name $type";
	publish(qq{
CREATE TABLE $table (id int PRIMARY KEY $columns);
SELECT ddlsync.register_table('$table')});
	if ($path eq 'add')
	{
		publish(qq{
INSERT INTO $table VALUES (1);
ALTER TABLE $table ADD COLUMN name $type DEFAULT $first});
	}
	else
	{
		publish("INSERT INTO $table VALUES (1, $first)");
		publish("ALTER TABLE $table ALTER COLUMN name TYPE $type") if $path eq 'convert';
	}
	publish(qq{
ALTER TABLE $table ADD COLUMN norm text GENERATED ALWAYS AS (lower(name)) STORED;
INSERT INTO $table VALUES (2, $second)});
	progress();

	my $collation = $path eq 'inherit' ? 'pg_unicode_fast' : '"default"';
	my $rows = qq{
SELECT id, pg_collation_for(name),
       name = CASE id WHEN 1 THEN $first ELSE $second END,
       norm = lower((CASE id WHEN 1 THEN $first ELSE $second END) COLLATE $collation)
FROM $table ORDER BY id};
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', $rows),
			"1|$collation|t|t\n2|$collation|t|t",
			"$id preserves the collation and both generated values on " . $node->name);
	}
}

$sub->stop;
$pub->stop;
done_testing();
