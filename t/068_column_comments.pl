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

$sub->stop;
$pub->stop;
done_testing();
