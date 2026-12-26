# Copyright (c) 2026, PostgreSQL Global Development Group

# Promote a caught-up subscriber standby after a failed apply transaction.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$sub->backup('base');
$standby->init_from_backup($sub, 'base', has_streaming => 1);
$standby->start;
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $standby->safe_psql('postgres', shift); }

my $rows = 'TABLE payments ORDER BY id; TABLE orders ORDER BY id';
sub blocked
{
	my ($node, $offset, $case) = @_;
	$node->wait_for_log(qr/ERROR:  type "public\.order_state" does not exist/, $offset);
	ok($node->poll_query_until('postgres', q{
SELECT NOT subenabled AND NOT EXISTS (
    SELECT FROM pg_stat_subscription WHERE subid = s.oid AND pid IS NOT NULL)
FROM pg_subscription s WHERE subname = 'sales'}),
		"$case\@stopped missing type disables the subscription and stops apply")
	  or die 'subscription still active after missing type';
	$pub->poll_query_until('postgres',
		q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'})
	  or die 'publisher slot still active';
	is($node->safe_psql('postgres', $rows), "1|10\n1",
		"$case\@rollback missing enum stops apply without partial DDL, writes or later payment");
}

publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY, amount int);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1);
INSERT INTO payments VALUES (1,10)});
check_payment($sub, 'sales', 1);
my $type = q{CREATE TYPE public.order_state AS ENUM ('open','paid')};
my $offset = -s $sub->logfile;
publish(qq{
$type;
BEGIN;
UPDATE payments SET amount = amount + 1 WHERE id = 1;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2,7);
ALTER TABLE orders ADD COLUMN state public.order_state NOT NULL DEFAULT 'open';
UPDATE orders SET state = 'paid' WHERE id = 2;
COMMIT;
INSERT INTO payments VALUES (2,20)});
blocked($sub, $offset, 'REC-18.disabled');

my ($node, $subid, $slot, $origin, $cutoff) = split /\|/, $sub->safe_psql('postgres', q{
SELECT ddlsync.local_node_id(), s.oid, subslotname, remote_lsn, pg_current_wal_insert_lsn()
FROM pg_subscription s JOIN pg_replication_origin_status ON external_id = 'pg_' || s.oid
WHERE subname = 'sales'});
$sub->wait_for_replay_catchup($standby);
$sub->stop('fast');
$standby->promote;
is(target($rows), "1|10\n1", 'REC-18.promote@rows only pre-migration rows survive promotion');
like(target(qq{\\set node_id '$node'
\\set subid $subid
\\set slot '$slot'
\\set origin_lsn '$origin'
\\set target_lsn '$cutoff'
\\i tools/subscriber_resume.sql}), qr/subscriber positions and mappings match/,
	'REC-18.promote@preflight disabled subscription retains its identity, origin and READY mappings');

# Promotion must not skip the failing transaction, even on a premature retry.
$offset = -s $standby->logfile;
target('ALTER SUBSCRIPTION sales ENABLE');
blocked($standby, $offset, 'REC-18.blocked');
is(target("SELECT remote_lsn FROM pg_replication_origin_status WHERE external_id = 'pg_$subid'"),
	$origin, 'REC-18.blocked@origin failed retry does not advance the origin');

target($type);
target('ALTER SUBSCRIPTION sales ENABLE');
check_payment($standby, 'sales', 2, 'REC-18.retry@progress the pending payment arrives once');
is(target($rows), "1|11\n2|20\n1|5|open\n2|7|paid",
	'REC-18.retry@rows both columns, order and payment changes commit exactly once');
publish(q{
ALTER TABLE orders RENAME COLUMN state TO status;
INSERT INTO orders (id) VALUES (3);
INSERT INTO payments VALUES (3,30)});
check_payment($standby, 'sales', 3, 'REC-18.next@progress the new payment arrives once');
is(target('SELECT id,qty,status FROM orders ORDER BY id'), "1|5|open\n2|7|paid\n3|5|open",
	'REC-18.next@defaults fresh migration and inserts still use both defaults');
is(target($rows), publish($rows), 'REC-18.next@rows both tables match the publisher');

$standby->stop;
$pub->stop;
done_testing();
