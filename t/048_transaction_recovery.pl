# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

publish("ALTER DATABASE postgres SET logical_decoding_work_mem = '64kB'");
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
publish(q{
CREATE TABLE payments (id int PRIMARY KEY);
CREATE TABLE imports (id int PRIMARY KEY, payload text);
SELECT ddlsync.register_table('payments');
SELECT ddlsync.register_table('imports')});
$pub->wait_for_catchup('sales');
publish("SELECT pg_stat_reset_replication_slot('sales')");

# Exceed the decoding limit before, inside and after the aborted savepoint.
publish(q{
BEGIN;
INSERT INTO imports SELECT i, repeat('before', 200) FROM generate_series(1, 1000) i;
SAVEPOINT trial;
ALTER TABLE imports ADD COLUMN discarded text DEFAULT 'draft';
INSERT INTO imports SELECT i, repeat('abort', 200), 'draft' FROM generate_series(1001, 2000) i;
ROLLBACK TO trial;
ALTER TABLE imports ADD COLUMN kept int DEFAULT 8;
INSERT INTO imports SELECT i, repeat('after', 200), 9 FROM generate_series(1001, 2000) i;
COMMIT;
INSERT INTO payments VALUES (1)});
check_payment($sub, 'sales', 1);
ok($pub->poll_query_until('postgres', q{
SELECT spill_count > 1 AND spill_bytes > pg_size_bytes('1 MB')
FROM pg_stat_replication_slots WHERE slot_name = 'sales'}),
	'TX-11.spill@spill logical decoding spilled multiple batches to disk');
is(target(q{
SELECT count(*), count(DISTINCT id) FILTER (WHERE
    (id BETWEEN 1 AND 1000 AND payload = repeat('before', 200) AND kept = 8)
 OR (id BETWEEN 1001 AND 2000 AND payload = repeat('after', 200) AND kept = 9))
FROM imports;
SELECT attname, format_type(atttypid, atttypmod), pg_get_expr(adbin, adrelid)
FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
WHERE attrelid = 'imports'::regclass AND attnum > 2 AND NOT attisdropped}),
	"2000|2000\nkept|integer|8", 'TX-11.spill@rows only committed rows and the final column survive');

# Fail partway through a transaction, after one migration and writes to
# both tables. A subsequent payment must also wait for reconciliation.
my $type = "CREATE TYPE order_state AS ENUM ('open', 'paid')";
publish(qq{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1);
$type});
$pub->wait_for_catchup('sales');
my $rows = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
my $batch = q{
ALTER TABLE orders ADD COLUMN qty int DEFAULT 4;
INSERT INTO orders VALUES (2, 5);
INSERT INTO payments VALUES (2);
ALTER TABLE orders ADD COLUMN state public.order_state DEFAULT 'open';
UPDATE orders SET state = 'paid' WHERE id = 2;};
my $offset = -s $sub->logfile;
publish("BEGIN; $batch COMMIT; INSERT INTO payments VALUES (3)");
$sub->poll_query_until('postgres',
	"SELECT NOT subenabled FROM pg_subscription WHERE subname = 'sales'")
  or die 'subscription still enabled after missing enum';
my $log = slurp_file($sub->logfile, $offset);
$log =~ /ERROR:  type "public\.order_state" does not exist.*?CONTEXT:.*?finished at ([[:xdigit:]]+\/[[:xdigit:]]+)/s
  or die 'missing finish LSN for the failed order migration';
my $lsn = $1;
is(target($rows), "1\n1", 'REC-10.skip@rollback no partial migration, inserts or later payment');

# Reproduce the entire transaction locally before skipping its exact LSN.
target("BEGIN; SET LOCAL pg_ddlsync.allow_subscriber_ddl = on; $type; $batch COMMIT");
is(target($rows), "1|4|open\n2|5|paid\n1\n2", 'REC-10.skip@reconciled reconciled both tables before resuming');
target("ALTER SUBSCRIPTION sales SKIP (lsn = '$lsn')");
target('ALTER SUBSCRIPTION sales ENABLE');
check_payment($sub, 'sales', 3);
like(slurp_file($sub->logfile, $offset), qr/completed skipping transaction at LSN \Q$lsn\E/,
	'REC-10.skip@skipped the worker skipped the reconciled transaction');
publish(q{
ALTER TABLE orders RENAME COLUMN state TO status;
INSERT INTO orders (id) VALUES (3);
INSERT INTO payments VALUES (4)});
check_payment($sub, 'sales', 4);
is(target($rows), "1|4|open\n2|5|paid\n3|4|open\n1\n2\n3\n4",
	'REC-10.skip@rows queued and new writes arrived exactly once');
is(target('SELECT pg_typeof(status), status FROM orders WHERE id = 3'),
	'order_state|open', 'REC-10.skip@next fresh DDL on the repaired column');
is(target('SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1'),
	"imports\norders\npayments", 'all three registrations survive');

ok($sub->poll_query_until('postgres', q{
SELECT apply_error_count = 1 AND sync_table_error_count = 0 AND confl_update_missing = 0
FROM pg_stat_subscription_stats WHERE subname = 'sales'}),
	'REC-10.skip@errors the missing type was the only apply error');
$sub->stop;
$pub->stop;
done_testing();
