# Copyright (c) 2026, PostgreSQL Global Development Group

# Distinguish the system column ctid from an ordinary quoted column "CTID".
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY, "CTID" text);
SELECT ddlsync.register_table('orders')});
$pub->wait_for_catchup('sales');

my $comments = q{
SELECT coalesce(col_description(attrelid, attnum), '<none>')
FROM pg_attribute WHERE attrelid = 'orders'::regclass AND attname IN ('ctid','CTID')
ORDER BY attnum};
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $before = $pub->safe_psql('postgres', $events);
for my $step (["'local'", 'local'], ['NULL', '<none>'])
{
	my ($sql, $value) = @$step;
	my $action = $sql eq 'NULL' ? 'clear' : 'set';
	$pub->safe_psql('postgres', "COMMENT ON COLUMN orders.ctid IS $sql");
	is($pub->safe_psql('postgres', $comments), "$value\n<none>",
		"NOTE-02.system\@$action-pub PostgreSQL applies $sql only to ctid");
	is($pub->safe_psql('postgres', $events), $before, "NOTE-02.system\@$action-events no system-column event");
}

for my $step (["'buyer''s note'", "buyer's note"], ['NULL', '<none>'])
{
	my ($sql, $value) = @$step;
	my $action = $sql eq 'NULL' ? 'clear' : 'set';
	$pub->safe_psql('postgres', qq{COMMENT ON COLUMN orders."CTID" IS $sql});
	$pub->wait_for_catchup('sales');
	is($pub->safe_psql('postgres', $events), ++$before, "NOTE-02.quoted\@$action-events one ordinary column event");
	is($sub->safe_psql('postgres', $comments), "<none>\n$value",
		"NOTE-02.quoted\@$action-sub subscriber applies $sql only to the quoted column");
}

# A domain constraint belongs to its type, not the registered table.
$_->safe_psql('postgres', 'CREATE DOMAIN price AS int CONSTRAINT positive CHECK (VALUE > 0)')
  for ($pub, $sub);
$pub->safe_psql('postgres', q{ALTER TABLE orders ADD COLUMN cost price});
$pub->wait_for_catchup('sales');
$before = $pub->safe_psql('postgres', $events);
$pub->safe_psql('postgres', q{COMMENT ON CONSTRAINT positive ON DOMAIN price IS 'local'});
my $domain = q{SELECT obj_description(oid, 'pg_constraint') FROM pg_constraint
WHERE contypid='price'::regtype AND conname='positive'};
is($pub->safe_psql('postgres', $domain), 'local', 'NOTE-03.domain@pub local domain comment');
is($pub->safe_psql('postgres', $events), $before, 'NOTE-03.domain@events domain comment emits no table event');
$pub->safe_psql('postgres', q{INSERT INTO orders(id,cost) VALUES (1,7)});
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', 'SELECT cost FROM orders'), '7', 'NOTE-03.domain@write later domain value arrives');
is($sub->safe_psql('postgres', $domain), '', 'NOTE-03.domain@sub domain constraint comment stays local');

# The primary key and its backing index can have independent descriptions.
$pub->safe_psql('postgres', q{
CREATE TABLE "order.list"("item""id" int CONSTRAINT "key.name" PRIMARY KEY);
COMMENT ON TABLE "order.list" IS $c$line one;
line two$c$;
COMMENT ON COLUMN "order.list"."item""id" IS $c$buyer's \note$c$;
COMMENT ON CONSTRAINT "key.name" ON "order.list" IS 'key description';
COMMENT ON INDEX "key.name" IS 'index description';
SELECT ddlsync.register_table('"order.list"')});
$pub->wait_for_catchup('sales');
my $report = "\\set table 'public.\"order.list\"'\n\\i tools/schema.sql";
my $metadata = $pub->safe_psql('postgres', $report);
is($sub->safe_psql('postgres', $report), $metadata, 'NOTE-04.report@bootstrap same metadata after bootstrap');
for my $entry (['table', 'line one;\\nline two'], ['column', "buyer's \\\\note"],
	['constraint', 'key description'], ['index', 'index description'])
{
	my ($part, $note) = @$entry;
	like($metadata, qr/\Q$note\E/, "NOTE-04.report\@$part includes $note");
}
$before = $pub->safe_psql('postgres', $events);
$pub->safe_psql('postgres', q{
BEGIN;
SAVEPOINT trial;
COMMENT ON TABLE "order.list" IS NULL;
ALTER TABLE "order.list" RENAME COLUMN "item""id" TO other;
ROLLBACK TO trial;
ALTER TABLE "order.list" RENAME CONSTRAINT "key.name" TO "new""key";
COMMENT ON INDEX "new""key" IS NULL;
COMMENT ON COLUMN "order.list"."item""id" IS 'replacement';
INSERT INTO "order.list" VALUES (1);
COMMIT});
$pub->wait_for_catchup('sales');
is($pub->safe_psql('postgres', $events), $before + 3, 'NOTE-04.rename@events only committed changes were emitted');
my $after = $sub->safe_psql('postgres', $report);
is($after, $pub->safe_psql('postgres', $report), 'NOTE-04.rename@compare reports agree after rename and comment changes');
like($after, qr/key description/, 'NOTE-04.rename@constraint key comment survives');
like($after, qr/replacement/, 'NOTE-04.rename@column new comment on original column');
unlike($after, qr/index description/, 'NOTE-04.rename@index only the index comment was cleared');
is($sub->safe_psql('postgres', 'SELECT "item""id" FROM "order.list"'), '1', 'NOTE-04.rename@write write uses original column name');

$sub->stop;
$pub->stop;
done_testing();
