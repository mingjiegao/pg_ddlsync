# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe wait_channel);
use Test::More;

my $table = 'CREATE TABLE orders (id int PRIMARY KEY)';
my $a = node('a', "$table; CREATE PUBLICATION p_biz FOR ALL TABLES");
is($a->safe_psql('postgres', q{
SELECT extversion,
       to_regprocedure('ddlsync.refresh_table(regclass)') IS NOT NULL,
       to_regprocedure('ddlsync.check_downstream(regclass)') IS NOT NULL
FROM pg_extension WHERE extname = 'pg_ddlsync'}),
	'1.0|t|t', 'a fresh 1.0 install provides both onboarding functions');

my $b = node('b', "$table; CREATE PUBLICATION p_down FOR ALL TABLES");
my $c = node('c', $table);
subscribe($a, $b, 'ab');
my $check = q{SELECT ddlsync.check_downstream('orders')};
is($b->safe_psql('postgres', $check), 'f', 'ROUTE-09.terminal@coverage no outgoing stream on a terminal node');
subscribe($b, $c, 'bc', 'p_down', 'WITH (streaming = off)');
is($a->safe_psql('postgres', $check), 't', 'first hop is covered');
my ($ret, $out, $err) = $b->psql('postgres', $check);
isnt($ret, 0, 'ROUTE-09.missing-ddl@rejected second hop reports missing channel');
like($err, qr/"bc".*"p_down".*"p_ddl"/, 'ROUTE-09.missing-ddl@diagnostic error identifies slot and publication');

$a->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1);
});
$a->wait_for_catchup('ab');
$b->wait_for_catchup('bc', 'replay', $b->lsn('insert'));
my $registered = q{SELECT count(*) FROM ddlsync.managed_tables
    WHERE relid = 'orders'::regclass};
is($c->safe_psql('postgres', $registered), '0', 'ROUTE-09.missing-ddl@registry a missed registration needs a refresh');
$c->safe_psql('postgres', 'ALTER SUBSCRIPTION bc ADD PUBLICATION p_ddl');
wait_channel($b, $c, 'bc');
is($b->safe_psql('postgres', $check), 't', 'ROUTE-09.covered-relay@coverage corrected second hop is covered');
my $refresh = q{SELECT ddlsync.refresh_table('orders')};
$a->safe_psql('postgres', $refresh);
$a->safe_psql('postgres', q{
CREATE INDEX orders_idx ON orders (id);
INSERT INTO orders VALUES (2);
});
$a->wait_for_catchup('ab');
$b->wait_for_catchup('bc', 'replay', $b->lsn('insert'));
is($c->safe_psql('postgres', $registered), '1', 'ROUTE-09.covered-relay@registry refresh is forwarded by a registered relay');
is($c->safe_psql('postgres', q{SELECT to_regclass('orders_idx'), count(*) FROM orders}),
	'orders_idx|2', 'ROUTE-09.covered-relay@rows index and data reached the last node');
is($b->safe_psql('postgres', q{SELECT ddl_sql LIKE '%CREATE TABLE%'
FROM ddlsync.ddl_channel WHERE op_type = 'register_table' AND ddl_sql LIKE 'EMPTY=0%'}),
	'f', 'ROUTE-03.populated-ready@payload populated table forwards just the signature');

# A new fan-out target joins after the table has rows. Force one schema
# mismatch and retry the original event after correcting the extra column.
my $d = node('d', "$table; ALTER TABLE orders ADD COLUMN extra int");
subscribe($a, $d, 'ad', 'p_ddl, p_biz', 'WITH (disable_on_error = true)');
my $stamp = q{SELECT registered_at FROM ddlsync.managed_tables
WHERE relid = 'orders'::regclass};
my $old = $b->safe_psql('postgres', $stamp);
$a->safe_psql('postgres', $refresh);
$d->poll_query_until('postgres',
	q{SELECT NOT subenabled FROM pg_subscription WHERE subname = 'ad'})
  or die 'expected the new subscriber to reject the incompatible table';
is($d->safe_psql('postgres', $registered), '0',
	'ROUTE-03.populated-ready@blocked no enrollment of incompatible table');
$a->safe_psql('postgres', 'INSERT INTO orders VALUES (3)');
$a->wait_for_catchup('ab');
is($b->safe_psql('postgres', 'SELECT count(*) FROM orders'), '3',
	'ROUTE-03.populated-ready@unaffected the existing subscriber continues to apply rows');
$d->safe_psql('postgres', 'ALTER TABLE orders DROP COLUMN extra');
$d->safe_psql('postgres', 'ALTER SUBSCRIPTION ad ENABLE');
$a->wait_for_catchup('ad');
$a->safe_psql('postgres', $refresh);
$a->safe_psql('postgres', q{
CREATE INDEX after_refresh ON orders (id);
ALTER TABLE orders ADD COLUMN amount int DEFAULT 10;
INSERT INTO orders VALUES (4, 40);
});
$a->wait_for_catchup('ad');
$a->wait_for_catchup('ab');
$b->wait_for_catchup('bc', 'replay', $b->lsn('insert'));
for my $n ($b, $c, $d)
{
	my $name = $n->name;
	is($n->safe_psql('postgres', "SELECT to_regclass('after_refresh')"), 'after_refresh',
		"ROUTE-03.populated-ready\@index-$name the next index reaches $name");
	is($n->safe_psql('postgres', $registered), '1',
		"ROUTE-03.populated-ready\@registry-$name exactly one registration after refresh");
	is($n->safe_psql('postgres', 'SELECT id, amount FROM orders ORDER BY id'),
		"1|10\n2|10\n3|10\n4|40", "ROUTE-03.populated-ready\@rows-$name initial copy and new rows applied exactly once");
}
is($b->safe_psql('postgres', $stamp), $old,
	'ROUTE-03.populated-ready@timestamps refresh keeps the original registration time');

# A transit node with a pre-existing table still needs bootstrap SQL for C.
my $empty = 'CREATE TABLE empty_orders (id int PRIMARY KEY)';
$b->safe_psql('postgres', $empty);
$a->safe_psql('postgres', "$empty; SELECT ddlsync.register_table('empty_orders')");
$a->wait_for_catchup('ab');
$b->wait_for_catchup('bc', 'replay', $b->lsn('insert'));
is($c->safe_psql('postgres', "SELECT to_regclass('empty_orders')"), 'empty_orders',
	'ROUTE-03.empty-missing@bootstrap empty table can still be created on the last hop');
# A new terminal joins the cascade after an earlier migration.
$a->safe_psql('postgres', 'ALTER TABLE empty_orders ADD COLUMN qty int DEFAULT 7');
$a->wait_for_catchup('ab');
$a->wait_for_catchup('ad');
$b->wait_for_catchup('bc', 'replay', $b->lsn('insert'));
my $empty_stamp = q{SELECT registered_at FROM ddlsync.managed_tables
WHERE relid = 'empty_orders'::regclass};
my @existing = ($a, $b, $c, $d);
my @before = map { $_->safe_psql('postgres', $empty_stamp) } @existing;
# Even with copy_data off, CREATE SUBSCRIPTION checks that relations already
# in the publication exist. Add the table after connecting the new node.
$b->safe_psql('postgres', 'CREATE PUBLICATION p_late');
my $late = node('late');
subscribe($b, $late, 'be', 'p_ddl, p_late', 'WITH (copy_data = false)');
$b->safe_psql('postgres', 'ALTER PUBLICATION p_late ADD TABLE empty_orders');
$a->safe_psql('postgres', q{
SELECT ddlsync.refresh_table('empty_orders');
SELECT ddlsync.refresh_table('empty_orders');
CREATE INDEX later ON empty_orders (qty);
INSERT INTO empty_orders (id) VALUES (1);
});
$a->wait_for_catchup('ab');
$a->wait_for_catchup('ad');
$b->wait_for_catchup($_, 'replay', $b->lsn('insert')) for qw(bc be);
is_deeply([map { $_->safe_psql('postgres', $empty_stamp) } @existing], \@before,
	'ROUTE-03.empty-missing@timestamps repeated refresh preserves existing registrations');
is($late->safe_psql('postgres', q{
SELECT relid, srsubstate FROM ddlsync.managed_tables JOIN pg_subscription_rel ON srrelid = relid}),
	'empty_orders|r', 'ROUTE-03.new-last-hop@registry repeated refresh creates one READY mapping');
is($late->safe_psql('postgres', q{
SELECT to_regclass('later'), id, qty FROM empty_orders}),
	'later|1|7', 'ROUTE-03.new-last-hop@rows empty target receives prior definition, new index and row');
$late->stop;
$d->stop;
$c->stop;
$b->stop;
$a->stop;
done_testing();
