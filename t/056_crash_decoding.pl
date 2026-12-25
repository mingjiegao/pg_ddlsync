# Copyright (c) 2026, PostgreSQL Global Development Group

# Interrupt replication on either side of the durable commit boundary.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(durable_node subscribe check_payment);

my $pub = durable_node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES', q{
wal_sender_timeout = 0
logical_decoding_work_mem = '64kB'});
my $sub = durable_node('sub');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

subscribe($pub, $sub, 'sales', undef, 'WITH (synchronous_commit = on)');
publish(q{
CREATE TABLE orders(id int PRIMARY KEY);
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1)});
$pub->wait_for_catchup('sales');

# Suppress periodic feedback and keepalive requests. The apply worker still
# commits durably, but the sender cannot learn about that commit yet.
$sub->append_conf('postgresql.conf', q{
wal_receiver_status_interval = 0
wal_receiver_timeout = 0});
$sub->restart;
publish(q{
BEGIN;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders VALUES (2, 4);
INSERT INTO payments VALUES (1);
COMMIT});
check_payment($sub, 'sales', 1);
my $applied = target(q{
SELECT pg_replication_origin_progress(external_id, true) FROM pg_replication_origin_status});
my $pending = qq{SELECT confirmed_flush_lsn < '$applied'::pg_lsn
FROM pg_replication_slots WHERE slot_name = 'sales'};
is(publish($pending), 't', 'CRASH-05.feedback commit is durable but unacknowledged');
$sub->stop('immediate');
is(publish($pending), 't', 'no final acknowledgment reached the sender');
$sub->append_conf('postgresql.conf', "wal_receiver_status_interval = '1s'");
$sub->start;
publish('UPDATE orders SET qty = qty + 1 WHERE id = 2; INSERT INTO payments VALUES (2)');
check_payment($sub, 'sales', 2);
$pub->wait_for_catchup('sales');
is(publish($pending), 'f', 'feedback passed the recovered commit');
my $rows = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
is(target($rows), "1|3\n2|5\n1\n2", 'CRASH-05.feedback recovered DDL and rows exactly once');
is(target(q{SELECT apply_error_count, confl_insert_exists FROM pg_stat_subscription_stats
WHERE subname = 'sales'}), '0|0', 'no replay error or duplicate insert');

# The spill files identify this still-open transaction before any commit.
my $batch = q{
ALTER TABLE orders ADD COLUMN payload text;
INSERT INTO orders SELECT i, 7, repeat('x', 1024) FROM generate_series(3, 2002) i;
INSERT INTO payments VALUES (3)};
my $writer = $pub->background_psql('postgres');
my $xid = $writer->query_safe("BEGIN; $batch; SELECT pg_current_xact_id()");
my $spilled = qq{SELECT EXISTS (SELECT FROM pg_ls_replslotdir('sales')
WHERE name LIKE 'xid-$xid-%.spill' AND size > 0)};
$pub->poll_query_until('postgres', $spilled) or die "transaction $xid did not spill";
is(target($rows), "1|3\n2|5\n1\n2", 'CRASH-06.spill unfinished batch did not reach the subscriber');
$pub->stop('immediate');
$writer->quit;
$pub->start;
is(publish($rows), "1|3\n2|5\n1\n2", 'CRASH-06.spill crash rolled back rows and the new column');
publish("BEGIN; $batch; COMMIT; INSERT INTO payments VALUES (4)");
check_payment($sub, 'sales', 4);
$pub->wait_for_catchup('sales');
is(publish($spilled), 'f', 'old spill files were cleaned up');
my $state = q{
SELECT count(*), count(*) FILTER (WHERE id BETWEEN 3 AND 2002 AND qty = 7
    AND payload = repeat('x', 1024)), count(*) FILTER (WHERE payload IS NULL AND
    (id, qty) IN ((1, 3), (2, 5))) FROM orders;
SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1;
SELECT * FROM payments ORDER BY id};
is($_->safe_psql('postgres', $state), "2002|2000|2\norders\npayments\n1\n2\n3\n4",
	'CRASH-06.spill retried migration and batch committed once on ' . $_->name) for ($pub, $sub);

is(target('\i tools/schema.sql'), publish('\i tools/schema.sql'), 'definitions match after both recoveries');

$sub->stop;
$pub->stop;
done_testing();
