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
	$pub->safe_psql('postgres', "COMMENT ON COLUMN orders.ctid IS $sql");
	is($pub->safe_psql('postgres', $comments), "$value\n<none>",
		"NOTE-02.system PostgreSQL applies $sql only to ctid");
	is($pub->safe_psql('postgres', $events), $before, 'no system-column event');
}

for my $step (["'buyer''s note'", "buyer's note"], ['NULL', '<none>'])
{
	my ($sql, $value) = @$step;
	$pub->safe_psql('postgres', qq{COMMENT ON COLUMN orders."CTID" IS $sql});
	$pub->wait_for_catchup('sales');
	is($pub->safe_psql('postgres', $events), ++$before, 'one ordinary column event');
	is($sub->safe_psql('postgres', $comments), "<none>\n$value",
		"NOTE-02.quoted subscriber applies $sql only to the quoted column");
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
is($pub->safe_psql('postgres', $domain), 'local', 'NOTE-03.domain local domain comment');
is($pub->safe_psql('postgres', $events), $before, 'domain comment emits no table event');
$pub->safe_psql('postgres', q{INSERT INTO orders(id,cost) VALUES (1,7)});
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', 'SELECT cost FROM orders'), '7', 'later domain value arrives');
is($sub->safe_psql('postgres', $domain), '', 'domain constraint comment stays local');

$sub->stop;
$pub->stop;
done_testing();
