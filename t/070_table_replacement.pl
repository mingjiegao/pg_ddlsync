# Copyright (c) 2026, PostgreSQL Global Development Group

# Reusing a name must not reuse the old registration or subscriber mapping.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
$pub->safe_psql('postgres', q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE orders(id int PRIMARY KEY, item int);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES(1,42);
INSERT INTO payments VALUES(1)});
check_payment($sub, 'sales', 1);

my $old = $sub->safe_psql('postgres', q{SELECT 'orders'::regclass::oid});
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $before = $pub->safe_psql('postgres', $events);
my $replace = q{
INSERT INTO orders VALUES(2,43);
DROP TABLE orders;
CREATE TABLE orders(id int PRIMARY KEY, item text);
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD COLUMN qty int DEFAULT 8;
INSERT INTO orders(id,item) VALUES(3,'new')};
$pub->safe_psql('postgres', qq{
BEGIN;
SAVEPOINT trial;
$replace;
ROLLBACK TO trial;
UPDATE orders SET item = 45 WHERE id = 1;
COMMIT;
INSERT INTO payments VALUES(2)});
check_payment($sub, 'sales', 2);
is($pub->safe_psql('postgres', $events), $before, 'TX-12.rollback@events cancelled replacement emits nothing');
is($sub->safe_psql('postgres', 'TABLE orders'), '1|45', 'TX-12.rollback@rows original row still writable');

$pub->safe_psql('postgres', "BEGIN; $replace; COMMIT");
$pub->safe_psql('postgres', 'INSERT INTO payments VALUES(3)');
check_payment($sub, 'sales', 3);
isnt($sub->safe_psql('postgres', q{SELECT 'orders'::regclass::oid}), $old, 'TX-12.commit@relation new subscriber relation');
is($sub->safe_psql('postgres', qq{
SELECT srrelid::regclass, srsubstate FROM pg_subscription_rel
WHERE srrelid IN ($old, 'orders'::regclass)}), 'orders|r', 'TX-12.commit@mapping only the new table has a READY mapping');
$pub->safe_psql('postgres', q{
ALTER TABLE orders RENAME item TO label;
UPDATE orders SET label = 'revised' WHERE id = 3;
INSERT INTO payments VALUES(4)});
check_payment($sub, 'sales', 4);
for my $node ($pub, $sub)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', 'SELECT relid FROM ddlsync.managed_tables ORDER BY relid::text'),
		"orders\npayments", "TX-12.commit\@registry-$name no stale registrations on $name");
	is($node->safe_psql('postgres', 'SELECT id,label,qty FROM orders'),
		'3|revised|8', "TX-12.commit\@rows-$name DDL and DML reach the replacement on $name");
}
$sub->stop;
$pub->stop;
done_testing();
