# Copyright (c) 2026, PostgreSQL Global Development Group

# Local dependencies can differ despite identical names and column layouts.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', q{
CREATE PUBLICATION p_biz FOR ALL TABLES;
CREATE FUNCTION valid_fee(int) RETURNS bool LANGUAGE sql IMMUTABLE RETURN $1 >= 0;
CREATE DOMAIN fee AS int DEFAULT 1 CHECK (valid_fee(VALUE));
CREATE DOMAIN rebate AS int});
my $sub = node('sub', q{
CREATE FUNCTION valid_fee(int) RETURNS bool LANGUAGE sql IMMUTABLE RETURN $1 >= 1;
CREATE DOMAIN fee AS int DEFAULT 9 CHECK (valid_fee(VALUE));
CREATE DOMAIN rebate AS int DEFAULT 7});
subscribe($pub, $sub, 'drift', undef, 'WITH (disable_on_error = true)');

sub publish { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
sub report { return "\\set table public.$_[0]\n\\i tools/schema.sql"; }

publish(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE bills(id int PRIMARY KEY);
SELECT ddlsync.register_table('bills');
INSERT INTO bills VALUES (1);
ALTER TABLE bills ADD COLUMN cost fee, ADD COLUMN discount rebate,
    ADD COLUMN fixed fee DEFAULT 4, ADD COLUMN waived fee DEFAULT NULL;
INSERT INTO bills(id) VALUES (2);
INSERT INTO payments VALUES (1)});
check_payment($sub, 'drift', 1);

my $values = 'SELECT id,cost,discount,fixed,waived FROM bills ORDER BY id';
my $old = "1|1||4|\n2|1||4|";
for my $n ($pub, $sub)
{
	is($n->safe_psql('postgres', $values), $old,
		'DOMAIN-03.values@' . $n->name . ' inherited, absent, explicit and NULL defaults');
	is($n->safe_psql('postgres', q{SELECT count(*) FROM pg_attrdef
WHERE adrelid='bills'::regclass AND adnum IN (2,3)}), '0',
		'DOMAIN-03.values@catalog-' . $n->name . ' no permanent column override');
}
my $bills = report('bills');
like(publish($bills), qr/"type public.fee", "domain default", "1"/, 'DOMAIN-03.compare@pub source domain default');
like(target($bills), qr/"type public.fee", "domain default", "9"/,
	'DOMAIN-03.compare@sub the local domain still differs');
like(publish($bills), qr/"function public.valid_fee\(integer\)", "definition", .*>= 0/,
	'DOMAIN-03.check-function@pub source function accepts zero');
like(target($bills), qr/"function public.valid_fee\(integer\)", "definition", .*>= 1/,
	'DOMAIN-03.check-function@sub domain CHECK depends on a local function');
target(q{CREATE OR REPLACE FUNCTION valid_fee(int) RETURNS bool LANGUAGE sql IMMUTABLE RETURN $1 >= 0});
for my $n ($pub, $sub)
{
	$n->safe_psql('postgres', 'ALTER DOMAIN fee SET DEFAULT 5; ALTER DOMAIN rebate DROP DEFAULT');
}
publish('INSERT INTO bills(id) VALUES (3); INSERT INTO payments VALUES (2)');
check_payment($sub, 'drift', 2);
is(target($values), "$old\n3|5||4|", 'DOMAIN-03.inherit@rows future rows use the changed domain');
is(target($bills), publish($bills), 'DOMAIN-03.inherit@report matching domain definitions after repair');

# Compare an empty, pre-existing target before enrollment. A column report
# alone cannot distinguish these same-named functions, enums and composites.
my $deps = q{
CREATE TYPE stage AS ENUM ('draft','done');
CREATE TYPE item AS (code text, n int);
CREATE FUNCTION cost_rule(int) RETURNS int LANGUAGE sql IMMUTABLE RETURN $1 * 2};
my $table = q{CREATE TABLE quotes(id int PRIMARY KEY, qty int DEFAULT 3,
    status stage, detail item, price int GENERATED ALWAYS AS (cost_rule(qty)) STORED)};
publish("$deps; $table");
target(qq{
CREATE TYPE stage AS ENUM ('done','draft','lost');
CREATE TYPE item AS (code text, n bigint);
CREATE FUNCTION cost_rule(int) RETURNS int LANGUAGE sql IMMUTABLE RETURN \$1 * 9;
$table});
my $quotes = report('quotes');
my $diff = target($quotes);
my $expected = publish($quotes);
for my $case (
	['enum', qr/"type public.stage", "labels", .*done.*draft.*lost/],
	['composite', qr/"type public.item", "fields", .*bigint/],
	['function', qr/"function public.cost_rule\(integer\)", "definition", .*\* 9/])
{
	like($diff, $case->[1], "DEP-01.$case->[0]\@sub local definition visible before registration");
	unlike($expected, $case->[1], "DEP-01.$case->[0]\@pub difference is confined to the target");
}
target(qq{
DROP TABLE quotes;
DROP TYPE stage,item;
DROP FUNCTION cost_rule(int);
$deps;
$table;
ALTER TABLE quotes ALTER COLUMN qty SET DEFAULT 9, ADD CONSTRAINT small CHECK (qty <= 5)});
$diff = target($quotes);
like($diff, qr/"column qty", "default", "9"/, 'DEP-01.default@report different default');
like($diff, qr/"constraint small", "definition", .*qty <= 5/, 'DEP-01.check@report stricter target');

# Registration and refresh reuse the target. A local CHECK can still stop
# apply. Verify the whole transaction retries after the operator fixes it.
publish(q{
SELECT ddlsync.register_table('quotes');
SELECT ddlsync.refresh_table('quotes');
INSERT INTO quotes VALUES (1,DEFAULT,'draft',ROW('a',1));
INSERT INTO payments VALUES (3)});
check_payment($sub, 'drift', 3);
my $offset = -s $sub->logfile;
publish(q{
BEGIN;
UPDATE quotes SET qty=6 WHERE id=1;
INSERT INTO quotes VALUES (2,8,'done',ROW('b',2));
INSERT INTO payments VALUES (4);
COMMIT});
$sub->wait_for_log(qr/violates check constraint "small"/, $offset);
$sub->poll_query_until('postgres', "SELECT NOT subenabled FROM pg_subscription WHERE subname='drift'")
  or die 'subscription did not stop';
my $rows = 'SELECT id,qty,status,(detail).code,price FROM quotes ORDER BY id';
is(target($rows), '1|3|draft|a|6', 'DEP-01.blocked@rows transaction rolled back');
is(target('SELECT max(id) FROM payments'), '3', 'DEP-01.blocked@payment later payment has not arrived');
target(q{
SET pg_ddlsync.allow_subscriber_ddl = on;
ALTER TABLE quotes DROP CONSTRAINT small, ALTER COLUMN qty SET DEFAULT 3;
ALTER SUBSCRIPTION drift ENABLE});
check_payment($sub, 'drift', 4, 'DEP-01.retry@payment');
publish('INSERT INTO quotes(id) VALUES (3); INSERT INTO payments VALUES (5)');
check_payment($sub, 'drift', 5);
is(target($rows), "1|6|draft|a|12\n2|8|done|b|16\n3|3|||6",
	'DEP-01.retry@rows historical, retried and new rows have matching generated values');
is(target($rows), publish($rows), 'DEP-01.retry@data same data after repair');
is(target($quotes), publish($quotes), 'DEP-01.retry@report same definitions after repair');

# pg_depend records the operator, not its implementation function.
my $fold = q{CREATE OR REPLACE FUNCTION eq_name(x text, y text)
RETURNS boolean LANGUAGE sql IMMUTABLE RETURN lower(x) = lower(y)};
publish($fold);
target(q{CREATE FUNCTION eq_name(x text, y text) RETURNS boolean LANGUAGE sql IMMUTABLE RETURN x = y});
$_->safe_psql('postgres', q{
CREATE OPERATOR public.=== (LEFTARG=text, RIGHTARG=text, FUNCTION=eq_name)}) for ($pub, $sub);
publish(q{
CREATE TABLE labels(id int PRIMARY KEY, code text,
    hit boolean GENERATED ALWAYS AS (code OPERATOR(public.===) 'a') STORED);
SELECT ddlsync.register_table('labels');
INSERT INTO labels VALUES (1,'A');
INSERT INTO payments VALUES (6)});
check_payment($sub, 'drift', 6);
my $hit = 'SELECT id,hit FROM labels ORDER BY id';
is(publish($hit), '1|t', 'DEP-01.operator@pub case-insensitive operator matches');
is(target($hit), '1|f', 'DEP-01.operator@sub same operator name, different stored value');
my $labels = report('labels');
like(publish($labels), qr/"operator public\.===\(text,text\)", "function", "public\.eq_name\(text,text\)"/,
	'DEP-01.operator@function operator report names the implementation');
isnt(target($labels), publish($labels), 'DEP-01.operator@report comparison reveals different function bodies');
target($fold);
is(target($labels), publish($labels), 'DEP-01.operator@repair aligned operator definitions');
publish(q{UPDATE labels SET code=code; INSERT INTO labels VALUES (2,'A'); INSERT INTO payments VALUES (7)});
check_payment($sub, 'drift', 7);
is(target($hit), "1|t\n2|t", 'DEP-01.operator@rows rewritten and new values agree after repair');

$sub->stop;
$pub->stop;
done_testing();
