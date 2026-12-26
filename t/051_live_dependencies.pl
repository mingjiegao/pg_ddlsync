# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

my $marker = 0;
sub progress
{
	++$marker;
	publish("INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'sales', $marker);
}

publish(q{
CREATE TABLE payments (id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE payments;
SELECT ddlsync.register_table('payments')});
progress();

# LIKE copies nextval() but does not transfer ownership of a serial sequence.
for my $option (qw(defaults all))
{
	my $case = "FORM-07.$option";
	my $template = "template_$option";
	my $copy = "copy_$option";
	my $seq = "${template}_id_seq";
	my $registry = 'SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1';
	my $before = target($registry);
	my $offset = -s $sub->logfile;
	++$marker;
	publish(qq{
CREATE TABLE $template (id serial PRIMARY KEY, label text);
CREATE TABLE $copy (LIKE $template INCLUDING $option);
ALTER PUBLICATION p_biz ADD TABLE $copy;
SELECT ddlsync.register_table('$copy');
INSERT INTO $template (label) VALUES ('first');
INSERT INTO $copy (label) VALUES ('queued');
INSERT INTO payments VALUES ($marker)});
	$sub->poll_query_until('postgres',
		"SELECT NOT subenabled FROM pg_subscription WHERE subname = 'sales'")
	  or die "$case subscription did not stop";
	$sub->wait_for_log(qr/ERROR:  relation "public\.$seq" does not exist/, $offset);
	is(target(qq{
SELECT to_regclass('$copy') IS NULL, NOT EXISTS (SELECT FROM payments WHERE id = $marker)}),
		't|t', "$case\@blocked no partial table or subsequent payment");

	is(target($registry), $before, "$case\@registry failed registration left the inventory intact");
	target("CREATE SEQUENCE $seq AS integer");
	target('ALTER SUBSCRIPTION sales ENABLE');
	check_payment($sub, 'sales', $marker, "$case\@resumed queued payment arrives once");
	is(target(qq{
SELECT pg_get_expr(adbin, adrelid), pg_get_serial_sequence('$copy', 'id') IS NULL
FROM pg_attrdef WHERE adrelid = '$copy'::regclass;
SELECT * FROM $copy}), "nextval('$seq'::regclass)|t\n2|queued",
		"$case\@recovered the copy references the shared sequence and receives the queued key");

	publish(qq{
ALTER TABLE $copy ADD COLUMN qty int DEFAULT 1;
INSERT INTO $template (label) VALUES ('third');
INSERT INTO $copy (label, qty) VALUES ('fresh', 2)});
	progress();
	is(target("SELECT * FROM $copy ORDER BY id; SELECT is_called FROM $seq"),
		"2|queued|1\n4|fresh|2\nf", "$case\@writes interleaved writes keep publisher keys and local counters");
}

# No primary key can mask a lost replica identity when the index is rebuilt.
publish(q{
CREATE TABLE products (sku int NOT NULL, label text);
ALTER PUBLICATION p_biz ADD TABLE products;
SELECT ddlsync.register_table('products');
CREATE UNIQUE INDEX by_sku ON products (sku);
ALTER TABLE products REPLICA IDENTITY USING INDEX by_sku;
INSERT INTO products VALUES (1, 'tea'), (2, 'coffee')});
progress();
my $identity = q{
SELECT indexrelid::regclass, pg_get_indexdef(indexrelid, 1, true), atttypid::regtype
FROM pg_index JOIN pg_attribute ON attrelid = indrelid AND attnum = indkey[0]
WHERE indrelid = 'products'::regclass AND indisreplident AND indisvalid};
is(target($identity), 'by_sku|sku|integer', 'INDEX-05.replica-key@initial initial identity');
publish(q{
ALTER TABLE products RENAME COLUMN sku TO code;
ALTER INDEX by_sku RENAME TO by_code});
progress();
is(target($identity), 'by_code|code|integer', 'INDEX-05.replica-key@rename identity follows both renames');
my $products = 'SELECT code, label FROM products ORDER BY code';
is(target($products), "1|tea\n2|coffee", 'INDEX-05.replica-key@history original rows are intact');
publish(q{
BEGIN;
ALTER TABLE products ALTER COLUMN code TYPE bigint;
UPDATE products SET code = 3333333333, label = 'mint' WHERE code = 1;
COMMIT});
progress();
is(target($identity), 'by_code|code|bigint', 'INDEX-05.replica-key@widen renamed identity survived widening');
is(target($products), "2|coffee\n3333333333|mint", 'INDEX-05.replica-key@update update found the old key');
publish('DELETE FROM products WHERE code = 3333333333');
progress();
is(target($products), '2|coffee', 'INDEX-05.replica-key@delete delete found only the new key');

publish(q{
CREATE TABLE jobs (id int PRIMARY KEY, team text, ready boolean);
ALTER PUBLICATION p_biz ADD TABLE jobs;
SELECT ddlsync.register_table('jobs');
INSERT INTO jobs VALUES (1, 'red', true), (2, 'red', false), (3, 'blue', true);
CREATE INDEX ready_jobs ON jobs (team) WHERE ready});
my $lookup = "SELECT array_agg(id ORDER BY id) FROM jobs WHERE team = 'red' AND ready";
for my $job (1, 2)
{
	publish("UPDATE jobs SET ready = NOT ready WHERE team = 'red'") if $job == 2;
	progress();
	my $result = target(qq{
SET enable_seqscan = off;
SET enable_bitmapscan = off;
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF) $lookup;
$lookup});
	like($result, qr/Index Scan using ready_jobs on jobs/, "INDEX-06.predicate\@scan-$job scanned the partial index");
	like($result, qr/\n\{$job\}\z/, "INDEX-06.predicate\@result-$job only job $job qualifies");
}
is(target('SELECT * FROM jobs ORDER BY id'), "1|red|f\n2|red|t\n3|blue|t",
	'INDEX-06.predicate@rows the other team is unchanged');
my $schema = '\i tools/schema.sql';
is(target($schema), publish($schema), 'all registrations, keys, defaults and index definitions match');

$sub->stop;
$pub->stop;
done_testing();
