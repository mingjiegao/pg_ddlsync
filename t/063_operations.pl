# Copyright (c) 2026, PostgreSQL Global Development Group

# A failed migration must leave no partial events. Cleanup can run while
# committed events await replay and a later migration is still uncommitted.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('source', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sink');
subscribe($pub, $sub, 'sales');
$pub->safe_psql('postgres', q{
CREATE TABLE orders(id int PRIMARY KEY);
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES(1);
INSERT INTO payments VALUES(1)});
$pub->wait_for_catchup('sales');

# Hold one table each, then access the second table in opposite order.
# Make the lock timeout win deterministically over deadlock detection.
my $a = $pub->background_psql('postgres');
my $b = $pub->background_psql('postgres', on_error_stop => 0);
my $pid_a = $a->query_safe('SELECT pg_backend_pid()');
my $pid_b = $b->query_safe('SELECT pg_backend_pid()');
my $first = q{
ALTER TABLE payments ADD COLUMN paid int DEFAULT 0;
UPDATE payments SET paid = paid + 1};
my $second = 'ALTER TABLE orders ADD COLUMN qty int DEFAULT 7';
$a->query_safe(q{
BEGIN;
SET LOCAL deadlock_timeout = '30s';
ALTER TABLE orders ADD COLUMN fee int DEFAULT 5});
$b->query_safe("BEGIN; SET LOCAL deadlock_timeout = '30s'; $first");
$a->query_until(qr/starting/, "\\echo starting\nALTER TABLE payments ADD COLUMN fee int DEFAULT 6;\n");
$pub->poll_query_until('postgres', "SELECT $pid_b = ANY(pg_blocking_pids($pid_a))")
  or die 'the first migration did not wait on payments';
my ($state, $failed) = $b->query(qq{
SET LOCAL lock_timeout = '250ms';
$second;
\\echo :SQLSTATE
ROLLBACK;});
ok($failed, 'CON-05.retry@rejected the second migration failed while waiting for orders');
is($state, '55P03', 'CON-05.retry@diagnostic lock timeout rather than a deadlock victim');
$b->quit;
$a->query_safe('COMMIT');
$pub->wait_for_catchup('sales');

my $events = q{SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type='ddl'};
my $rows = 'TABLE orders ORDER BY id; TABLE payments ORDER BY id';
my $registry = 'SELECT relid FROM ddlsync.managed_tables ORDER BY relid::text';
is($pub->safe_psql('postgres', $events), '2', 'CON-05.retry@events only the winning migration emitted DDL');
for my $node ($pub, $sub)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', $rows), "1|5\n1|6",
		"CON-05.retry\@rollback-$name failed first ALTER and update rolled back on $name");
	is($node->safe_psql('postgres', $registry), "orders\npayments",
		"CON-05.retry\@registry-$name both registrations survived on $name");
}

# Retry the identical two-table migration while the subscriber is behind.
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
$pub->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'")
  or die 'sales is still active';
$pub->safe_psql('postgres', "BEGIN; $first; $second; COMMIT");
is($pub->safe_psql('postgres', $events), '4', 'CON-05.retry@committed retry emitted two additional events');
is($pub->safe_psql('postgres', $rows), "1|5|7\n1|6|1",
	'CON-05.retry@rows a single payment increment and both new columns');
is($sub->safe_psql('postgres', $rows), "1|5\n1|6", 'REC-16.cleanup@pending retry is still awaiting replay');

# A concurrent maintenance session sees only committed channel history.
$a->query_safe(q{
BEGIN;
ALTER TABLE orders RENAME COLUMN qty TO amount;
INSERT INTO orders VALUES(2, 8, 9)});
my $cleanup = q{
SET lock_timeout = '3s';
\set retention '1 microsecond'
\set apply on
\i tools/cleanup.sql
VACUUM ddlsync.ddl_channel;};
like($pub->safe_psql('postgres', $cleanup), qr/Deleted 6 channel rows/,
	'REC-16.cleanup@removed cleanup removed two registrations and four committed changes');
$a->query_safe('COMMIT');
$a->quit;
is($pub->safe_psql('postgres', $events), '1', 'REC-16.cleanup@retained concurrent rename survived cleanup');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', $rows), "1|5|7\n2|8|9\n1|6|1",
	'REC-16.cleanup@backlog the retry and concurrent migration replayed in order');

$pub->safe_psql('postgres', q{
ALTER TABLE orders ALTER COLUMN amount SET DEFAULT 42;
INSERT INTO orders(id) VALUES(3)});
$pub->wait_for_catchup('sales');
for my $node ($pub, $sub)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', $rows), "1|5|7\n2|8|9\n3|5|42\n1|6|1",
		"REC-16.cleanup\@next-$name next migration and write on $name");
	is($node->safe_psql('postgres', $registry), "orders\npayments",
		"REC-16.cleanup\@registry-$name cleanup kept both registrations on $name");
}
$sub->stop;
$pub->stop;
done_testing();
