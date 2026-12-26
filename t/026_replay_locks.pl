# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 's');

$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY, qty int);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1, 2);
ALTER TABLE orders ADD CONSTRAINT positive CHECK (qty > 0) NOT VALID;
});
$pub->wait_for_catchup('s');

my $reader = $sub->background_psql('postgres');
$reader->query_safe('BEGIN; SELECT * FROM orders');
my $pid = $reader->query_safe('SELECT pg_backend_pid()');

$pub->safe_psql('postgres', q{
CREATE INDEX qty_idx ON orders(qty);
ALTER INDEX qty_idx RENAME TO orders_qty;
COMMENT ON INDEX orders_qty IS 'lookup';
COMMENT ON TABLE orders IS 'sales';
COMMENT ON COLUMN orders.qty IS 'units';
COMMENT ON CONSTRAINT positive ON orders IS 'minimum';
ALTER TABLE orders VALIDATE CONSTRAINT positive;
INSERT INTO payments SELECT generate_series(1, 10000);
ALTER TABLE orders ALTER COLUMN qty TYPE bigint;
INSERT INTO payments VALUES (10001);
ALTER TABLE orders ADD COLUMN note text;
INSERT INTO orders VALUES (2, 3, 'after');
});

# Wait for a real conflict, then inspect catalogs without joining the lock
# queue. Only the type change should wait, after the payment has committed.
ok($sub->poll_query_until('postgres', qq{
SELECT EXISTS (
    SELECT FROM pg_locks l JOIN pg_stat_subscription s USING (pid)
    WHERE s.subname = 's' AND l.relation = 'orders'::regclass
      AND NOT l.granted AND l.mode = 'AccessExclusiveLock'
      AND $pid = ANY(pg_blocking_pids(l.pid)))}),
	'CON-02.table-rewrite@wait ALTER TYPE waits for the subscriber reader')
  or die 'ALTER TYPE did not wait for the subscriber reader';
is($sub->safe_psql('postgres', 'SELECT count(*) FROM payments'), '10000',
	'CON-02.ordinary-index@progress unrelated writes reach the subscriber while the reader is active');
is($sub->safe_psql('postgres', q{
SELECT obj_description(to_regclass('orders_qty'), 'pg_class'),
       obj_description(conrelid, 'pg_class'), col_description(conrelid, 2),
       obj_description(oid, 'pg_constraint'), convalidated
FROM pg_constraint WHERE conrelid = 'orders'::regclass AND conname = 'positive'}),
	'lookup|sales|units|minimum|t',
	'CON-02.ordinary-index@metadata index build, rename, comments and validation coexist with the reader');

$reader->query_safe('COMMIT');
$reader->quit;
$pub->wait_for_catchup('s');
is($sub->safe_psql('postgres', 'SELECT pg_typeof(qty), note FROM orders WHERE id = 2'),
	'bigint|after', 'CON-02.table-rewrite@rows rewrite, ADD COLUMN and its dependent write finish after the reader commits');

is($sub->safe_psql('postgres', 'SELECT count(*) FROM payments'), '10001',
	'CON-02.table-rewrite@progress the queued payment follows the rewrite');

$sub->stop;
$pub->stop;
done_testing();
