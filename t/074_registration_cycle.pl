# Copyright (c) 2026, PostgreSQL Global Development Group

# Queue an unregister while paused, then fail after re-registering in apply.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment wait_channel);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

sub wait_paused
{
	$sub->poll_query_until('postgres',
		q{SELECT NOT subenabled FROM pg_subscription WHERE subname = 'sales'})
	  or die 'subscription still enabled';
	$pub->poll_query_until('postgres',
		q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'})
	  or die 'subscriber still connected';
}

sub resume
{
	my ($id, $case) = @_;
	target('ALTER SUBSCRIPTION sales ENABLE');
	check_payment($sub, 'sales', $id, "REG-01.$case\@progress payment $id arrives once");
	wait_channel($pub, $sub, 'sales');
}

sub reject_paused
{
	my ($op) = @_;
	my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
	my $before = publish($events);
	my ($rc, undef, $err) = $pub->psql('postgres', "SELECT ddlsync.${op}_table('orders')");
	isnt($rc, 0, "REG-01.paused-$op\@rejected fails while paused");
	like($err, qr/logical replication slot "sales" is not ready/,
		"REG-01.paused-$op\@diagnostic identifies the inactive slot");
	is(publish($events), $before, "REG-01.paused-$op\@events emits no event");
}

publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1);
INSERT INTO payments VALUES (1)});
check_payment($sub, 'sales', 1);
my $stamp = q{SELECT registered_at FROM ddlsync.managed_tables WHERE relid = 'orders'::regclass};
my $initial = target($stamp);
my $state = q{
SELECT srsubstate, relid IS NOT NULL FROM pg_subscription_rel
LEFT JOIN ddlsync.managed_tables ON relid = srrelid WHERE srrelid = 'orders'::regclass;
TABLE orders ORDER BY id;
TABLE payments ORDER BY id};
target('ALTER SUBSCRIPTION sales DISABLE');
wait_paused();
reject_paused('refresh');
publish(q{
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
SELECT ddlsync.unregister_table('orders');
INSERT INTO orders VALUES (2,7);
INSERT INTO payments VALUES (2)});
reject_paused('register');
is(publish($stamp), '', 'REG-01.paused-register@registry orders remain unregistered on publisher');
is(target($state), "r|t\n1\n1", 'REG-01.pause@rows subscriber still has the original table and registration');

resume(2, 'unregister');
my $detached = "r|f\n1|5\n2|7\n1\n2";
is(target($state), $detached,
	'REG-01.unregister@rows queued DDL applies first and native writes continue on the READY mapping');

# The new registration must roll back with the failed ALTER, even though
# the existing mapping is still used for native writes.
my $type = 'CREATE DOMAIN units AS int CHECK (VALUE >= 0)';
my $offset = -s $sub->logfile;
publish(qq{
$type;
BEGIN;
SELECT ddlsync.register_table('orders');
UPDATE orders SET qty = qty + 1 WHERE id = 2;
ALTER TABLE orders ADD COLUMN reserved units DEFAULT 0;
INSERT INTO orders VALUES (3,9,1);
COMMIT;
INSERT INTO payments VALUES (3)});
$sub->wait_for_log(qr/type "public\.units" does not exist/, $offset);
wait_paused();
is(target($state), $detached,
	'REG-01.rollback@rows failed ALTER leaves no registration, partial update or later payment');

target($type);
resume(3, 'retry');
is(target($state), "r|t\n1|5|0\n2|8|0\n3|9|1\n1\n2\n3",
	'REG-01.retry@rows registration and migration commit once without copying old rows');
my $renewed = target($stamp);
isnt($renewed, $initial, 'REG-01.retry@timestamp re-registration gets a new timestamp');
my $source = publish($stamp);
publish(q{
SELECT ddlsync.refresh_table('orders');
ALTER TABLE orders RENAME COLUMN reserved TO allocated;
INSERT INTO orders (id) VALUES (4);
INSERT INTO payments VALUES (4)});
check_payment($sub, 'sales', 4, 'REG-01.next@progress the new payment arrives once');
is(publish($stamp), $source, 'REG-01.refresh@publisher publisher retains the new timestamp');
is(target($stamp), $renewed, 'REG-01.refresh@subscriber subscriber retains the new timestamp');
is(target('SELECT id,qty,allocated FROM orders ORDER BY id'), "1|5|0\n2|8|0\n3|9|1\n4|5|0",
	'REG-01.next@rows subsequent rename and defaults work on the same rows');

$sub->stop;
$pub->stop;
done_testing();
