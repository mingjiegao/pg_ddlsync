# Copyright (c) 2026, PostgreSQL Global Development Group

# PostgreSQL 19 cases where a rewrite or rename affects dependent objects.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');
my $marker = 0;

sub migrate
{
	my ($sql) = @_;
	++$marker;
	$a->query_safe("$sql;\nINSERT INTO payments VALUES ($marker)", verbose => 0);
	check_payment($sub, 'sales', $marker);
}

sub both
{
	my ($sql, $expected, $label, $check) = @_;
	is($a->query_safe($sql, verbose => 0), $expected, "$check-pub $label");
	is($b->query_safe($sql, verbose => 0), $expected, "$check-sub $label");
}

sub rejected
{
	my ($sql, $state, $id, $variant) = @_;
	my $check = $id . '@' . (defined $variant ? "$variant-" : '');
	my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
	my $before = $a->query_safe($events);
	my ($rc, undef, $err) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /ERROR:\s+$state:/, $check . "error rejected with $state") or diag($err);
	is($a->query_safe($events), $before, $check . 'events emits no event');
}

# identity.sql: change the identity property and widen the same existing column.
migrate(q{
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE jobs (id int PRIMARY KEY, code int, old int GENERATED ALWAYS AS IDENTITY);
SELECT ddlsync.register_table('jobs');
INSERT INTO jobs(id,code) VALUES (1,42);
ALTER TABLE jobs ALTER code SET NOT NULL, ALTER code ADD GENERATED ALWAYS AS IDENTITY,
    ALTER code TYPE bigint;
ALTER TABLE jobs ALTER old DROP IDENTITY, ALTER old DROP NOT NULL, ALTER old TYPE bigint;
INSERT INTO jobs(id,old) VALUES (2,NULL), (3,3000000000)});
both(q{
SELECT a.atttypid::regtype, a.attnotnull, a.attidentity, s.seqtypid::regtype, s.seqmax
FROM pg_attribute a JOIN pg_sequence s ON s.seqrelid=pg_get_serial_sequence('jobs','code')::regclass
WHERE a.attrelid='jobs'::regclass AND a.attname='code'},
	'bigint|t|a|bigint|9223372036854775807', 'both column and sequence widen', 'MIX-16.add@definition');
both(q{
SELECT atttypid::regtype, attnotnull, attidentity='', to_regclass('jobs_old_seq') IS NULL
FROM pg_attribute WHERE attrelid='jobs'::regclass AND attname='old'},
	'bigint|f|t|t', 'removes identity and its sequence', 'MIX-16.drop@definition');
both('SELECT id,code FROM jobs ORDER BY id', "1|42\n2|1\n3|2",
	'preserves old values and supplies new keys', 'MIX-16.add@rows');
both('SELECT id,old FROM jobs ORDER BY id', "1|1\n2|\n3|3000000000",
	'retains the original key and permits NULL and bigint values', 'MIX-16.drop@rows');
is($b->query_safe('SELECT is_called FROM jobs_code_seq'), 'f', 'MIX-16.add@counter no local sequence advance');

# DROP IDENTITY must precede removal of the column's named NOT NULL.
migrate(q{
ALTER TABLE jobs ALTER code DROP IDENTITY, DROP CONSTRAINT jobs_code_not_null;
INSERT INTO jobs(id) VALUES (4)});
both(q{SELECT attnotnull, attidentity='', to_regclass('jobs_code_seq') IS NULL
FROM pg_attribute WHERE attrelid='jobs'::regclass AND attname='code'},
	'f|t|t', 'removes identity, its sequence and NOT NULL', 'MIX-16.named-drop@definition');

# The first action removes the CHECK before the explicit conditional drop.
migrate(q{
BEGIN;
SET LOCAL client_min_messages = warning;
ALTER TABLE jobs ADD CONSTRAINT positive CHECK (old > 0);
ALTER TABLE jobs DROP COLUMN old, DROP CONSTRAINT IF EXISTS positive,
    ADD CONSTRAINT positive CHECK (code > 0);
COMMIT});
both('SELECT * FROM jobs ORDER BY id', "1|42\n2|1\n3|2\n4|",
	'preserves earlier keys and accepts a NULL', 'MIX-16.named-drop@rows');
both(q{SELECT pg_get_constraintdef(oid) FROM pg_constraint
WHERE conrelid='jobs'::regclass AND conname='positive'},
	'CHECK ((code > 0))', 'reuses the removed constraint name', 'MIX-16.implicit-drop@definition');

# alter_table.sql: ADD PRIMARY KEY must use the replacement NOT NULL name
# even if the explicit constraint comes after the key in the same statement.
my $drop = 'ALTER id DROP NOT NULL';
my $pk = 'ADD PRIMARY KEY (id)';
my $nn = 'ADD CONSTRAINT named_nn NOT NULL id';
for my $case (
	['column', "$drop, $pk", 'orders_id_not_null'],
	['constraint', "DROP CONSTRAINT original_nn, $pk", 'orders_id_not_null'],
	['key-first', "$drop, $pk, $nn", 'named_nn'],
	['named-first', "$drop, $nn, $pk", 'named_nn'])
{
	my ($key, $actions, $name) = @$case;
	my $id = "MIX-17.$key";
	migrate(qq{
CREATE TABLE orders (id int CONSTRAINT original_nn NOT NULL);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1),(2);
ALTER TABLE orders $actions;
UPDATE orders SET id=3 WHERE id=1;
DELETE FROM orders WHERE id=2});
	my $names = q{SELECT conname, contype, convalidated FROM pg_constraint
WHERE conrelid='orders'::regclass ORDER BY contype};
	both($names, "$name|n|t\norders_pkey|p|t", 'one replacement and one key', "$id\@definition");
	both('TABLE orders', '3', 'new key identifies the intended rows', "$id\@writes");
	migrate('ALTER TABLE orders DROP CONSTRAINT orders_pkey');
	both($names, "$name|n|t", 'dropping the key preserves NOT NULL', "$id\@drop");
	migrate('DROP TABLE orders');
}

for my $case (qw(valid retry))
{
	my $id = "MIX-18.$case";
	my $table = "items_$case";
	my $qty = $case eq 'valid' ? 1 : 0;
	migrate(qq{
CREATE TABLE $table (id int PRIMARY KEY, cost bigint, qty int);
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,10,$qty);
ALTER TABLE $table ADD CONSTRAINT positive CHECK(qty>0) NOT VALID});
	my $state = qq{SELECT pg_typeof(cost), convalidated, cost, qty FROM $table, pg_constraint
WHERE conrelid='$table'::regclass AND conname='positive' ORDER BY id};
	my $alter = "ALTER TABLE $table VALIDATE CONSTRAINT positive, ALTER cost TYPE int";
	if (!$qty)
	{
		rejected($alter, '23514', $id);
		both($state, 'bigint|f|10|0', 'failed validation leaves the old type and row', "$id\@unchanged");
		$a->query_safe("UPDATE $table SET qty=1");
	}
	migrate("$alter; INSERT INTO $table VALUES(2,20,2)");
	both($state, "integer|t|10|1\ninteger|t|20|2", 'validated and rewrote old rows', "$id\@validated");
}

# Test both copying indexes at registration and adding them to a managed table.
sub register_indexes
{
	my ($case, $table, $definition, $indexes) = @_;
	$a->query_safe("CREATE TABLE $table ($definition)");
	$a->query_safe($indexes) if $case eq 'bootstrap';
	$a->query_safe("SELECT ddlsync.register_table('$table')");
	$a->query_safe($indexes) if $case eq 'live';
}

# replica_identity.sql: no primary key can mask the loss of the UNIQUE index.
for my $case (qw(bootstrap live))
{
	my $id = "INDEX-07.$case";
	my $table = "products_$case";
	my $index = "sku_$case";
	register_indexes($case, $table, 'sku int NOT NULL, label text', qq{
ALTER TABLE $table ADD CONSTRAINT $index UNIQUE (sku);
ALTER TABLE $table REPLICA IDENTITY USING INDEX $index;
COMMENT ON CONSTRAINT $index ON $table IS 'key';
COMMENT ON INDEX $index IS 'lookup'});
	my $identity = qq{
SELECT c.conname, i.indisreplident, i.indisvalid, obj_description(c.oid,'pg_constraint'),
       obj_description(i.indexrelid,'pg_class')
FROM pg_constraint c JOIN pg_index i ON i.indexrelid=c.conindid
WHERE c.conrelid='$table'::regclass AND c.contype='u'};
	migrate("INSERT INTO $table VALUES (1,'tea'), (2,'coffee')");
	both($identity, "$index|t|t|key|lookup", 'initial identity and both comments', "$id\@initial");
	migrate(qq{
BEGIN;
ALTER TABLE $table ALTER sku TYPE bigint;
UPDATE $table SET sku=3333333333, label='mint' WHERE sku=1;
COMMIT});
	both($identity, "$index|t|t|key|lookup", 'identity and comments survive rewrite', "$id\@rewrite");
	my $rows = "SELECT * FROM $table ORDER BY sku";
	both($rows, "2|coffee\n3333333333|mint", 'update finds the old key', "$id\@update");
	migrate("DELETE FROM $table WHERE sku=3333333333");
	both($rows, '2|coffee', 'delete finds the new key', "$id\@delete");
}

migrate(q{
CREATE TABLE codes (id int, label text);
SELECT ddlsync.register_table('codes');
ALTER TABLE codes REPLICA IDENTITY FULL;
INSERT INTO codes VALUES (1,'tea'), (2,'coffee'), (NULL,'bad');
ALTER TABLE codes ADD CONSTRAINT id_nn NOT NULL id NOT VALID;
CREATE UNIQUE INDEX by_id ON codes(id)});
my $switch = 'ALTER TABLE codes REPLICA IDENTITY USING INDEX by_id';
rejected($switch, '55000', 'INDEX-07.pending', 'null');
my $status = q{
SELECT relreplident, indisreplident, attnotnull, convalidated
FROM pg_class c JOIN pg_index i ON i.indrelid=c.oid
JOIN pg_attribute a ON a.attrelid=c.oid AND a.attnum=i.indkey[0]
LEFT JOIN pg_constraint k ON k.conrelid=c.oid AND k.conname='id_nn'
WHERE c.oid='codes'::regclass};
both($status, 'f|f|t|f', 'unvalidated NOT NULL retains FULL', 'INDEX-07.pending@full');
both('SELECT label FROM codes WHERE id IS NULL', 'bad', 'old NULL preserved', 'INDEX-07.pending@history');
migrate('DELETE FROM codes WHERE id IS NULL');
rejected($switch, '55000', 'INDEX-07.pending', 'unvalidated');
migrate("ALTER TABLE codes VALIDATE CONSTRAINT id_nn; $switch");
both($status, 'i|t|t|t', 'validated column eligible', 'INDEX-07.pending@switch');
rejected('ALTER TABLE codes ALTER id DROP NOT NULL', '42P16', 'INDEX-07.pending', 'active');
migrate(q{UPDATE codes SET id=3 WHERE id=1; DELETE FROM codes WHERE id=2});
both('TABLE codes', '3|tea', 'writes use the validated identity', 'INDEX-07.pending@writes');
migrate(q{
ALTER TABLE codes REPLICA IDENTITY FULL;
ALTER TABLE codes ALTER id DROP NOT NULL;
UPDATE codes SET id=NULL WHERE id=3});
both($status, 'f|f|f|', 'NOT NULL removed after switch to FULL', 'INDEX-07.pending@nullable');
both('TABLE codes', '|tea', 'FULL permits a nullable column again', 'INDEX-07.pending@update');

# generated_stored.sql: choose matches that move when the expression changes.
# Do not prefer the primary key ordering for array_agg over the tested index.
sub indexed_rows
{
	my ($table, $label, $totals, $plain, $expr, $partial) = @_;
	both("SELECT array_agg(total ORDER BY id) FROM $table", $totals, 'totals', "$label-totals");
	for my $spec (['plain', 'total=4', $plain], ['expr', 'total*3=24', $expr],
		['partial', "bucket='x' AND total%5=1", $partial])
	{
		my ($suffix, $where, $expected) = @$spec;
		my $index = "${table}_$suffix";
		my $lookup = "SELECT array_agg(id ORDER BY id) FROM $table WHERE $where";
		for my $node ($pub, $sub)
		{
			my $result = $node->safe_psql('postgres', qq{
SET enable_seqscan=off; SET enable_bitmapscan=off; SET enable_presorted_aggregate=off;
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF) $lookup;
$lookup});
			like($result, qr/Index Scan using $index on $table.*\n\Q$expected\E\z/s,
				"$label-$suffix-" . $node->name . " $index finds $expected");
		}
	}
}

for my $case (qw(bootstrap live))
{
	my $id = "INDEX-08.$case";
	my $table = "totals_$case";
	register_indexes($case, $table, q{id int PRIMARY KEY, qty int, bucket text,
    total int GENERATED ALWAYS AS (qty * 2) STORED CHECK(total<50)}, qq{
CREATE INDEX ${table}_plain ON $table(total);
CREATE INDEX ${table}_expr ON $table((total * 3));
CREATE INDEX ${table}_partial ON $table(bucket) WHERE total%5=1});
	migrate("INSERT INTO $table(id,qty,bucket) SELECT i,i,'x' FROM generate_series(1,5) i");
	my $alter = "ALTER TABLE $table ALTER total SET EXPRESSION AS";
	rejected("$alter (qty * 100)", '23514', $id);
	indexed_rows($table, "$id\@rejected", '{2,4,6,8,10}', '{2}', '{4}', '{3}');
	migrate("$alter (qty * 4)");
	indexed_rows($table, "$id\@rewritten", '{4,8,12,16,20}', '{1}', '{2}', '{4}');
	migrate(qq{UPDATE $table SET qty=4 WHERE id=3;
DELETE FROM $table WHERE id=4;
INSERT INTO $table(id,qty,bucket) VALUES (6,1,'x')});
	indexed_rows($table, "$id\@writes", '{4,8,16,20,4}', '{1,6}', '{2}', '{3}');
}

# Rewriting lo alone would temporarily violate the shared CHECK.
migrate(q{
CREATE TABLE bounds (id int PRIMARY KEY,
    lo int GENERATED ALWAYS AS (id*2) STORED,
    hi int GENERATED ALWAYS AS (id*3) STORED,
    CONSTRAINT ordered CHECK (lo < hi));
SELECT ddlsync.register_table('bounds');
INSERT INTO bounds (id) VALUES (1)});
my $pair = 'ALTER TABLE bounds ALTER lo SET EXPRESSION AS (id*4), ALTER hi SET EXPRESSION AS';
rejected("$pair (id*3)", '23514', 'KEY-08.paired');
both('TABLE bounds', '1|2|3', 'rejection preserves both values', 'KEY-08.paired@unchanged');
migrate("$pair (id*5); INSERT INTO bounds (id) VALUES (2)");
both('SELECT * FROM bounds ORDER BY id', "1|4|5\n2|8|10",
	'the shared CHECK sees both new expressions', 'KEY-08.paired@recomputed');

# index_including.sql: attach a covering index, then rename it from the index side.
migrate(q{
CREATE TABLE stock (id int PRIMARY KEY, a int, b int, extra text);
SELECT ddlsync.register_table('stock');
INSERT INTO stock VALUES(1,10,20,NULL);
CREATE UNIQUE INDEX pair ON stock(a,b) INCLUDE(extra)});
my $oid = $b->query_safe("SELECT 'pair'::regclass::oid");
migrate(q{ALTER TABLE stock ADD UNIQUE USING INDEX pair;
ALTER INDEX pair RENAME TO renamed});
is($b->query_safe("SELECT 'renamed'::regclass::oid"), $oid, 'INDEX-09.cover@reuse reuses index');
both(q{
SELECT conname, indexrelid::regclass, indnkeyatts, indnatts FROM pg_constraint c
JOIN pg_index i ON i.indexrelid=c.conindid WHERE c.conrelid='stock'::regclass AND c.contype='u'},
	'renamed|renamed|2|3', 'constraint follows index rename', 'INDEX-09.cover@rename');
my $duplicate = "INSERT INTO stock VALUES(2,10,20,'other')";
rejected($duplicate, '23505', 'INDEX-09.cover');
migrate("ALTER TABLE stock DROP CONSTRAINT renamed; $duplicate");
both(q{SELECT *, to_regclass('renamed') IS NULL FROM stock ORDER BY id},
	"1|10|20||t\n2|10|20|other|t", 'drop removes both objects and permits duplicate', 'INDEX-09.cover@drop');

# Reuse the constraint name while switching replica identity to another column.
migrate(q{
CREATE TABLE swaps (old_id int NOT NULL, new_id int NOT NULL, label text,
    CONSTRAINT swap_key UNIQUE (old_id));
ALTER TABLE swaps REPLICA IDENTITY USING INDEX swap_key;
SELECT ddlsync.register_table('swaps');
INSERT INTO swaps VALUES (1,2,'one'), (2,1,'two');
CREATE UNIQUE INDEX next_key ON swaps(new_id)});
my $next_key = $b->query_safe("SELECT 'next_key'::regclass::oid");
my $replace = q{ALTER TABLE swaps DROP CONSTRAINT IF EXISTS swap_key,
    ADD CONSTRAINT swap_key UNIQUE USING INDEX next_key, REPLICA IDENTITY USING INDEX swap_key};
my $key = q{SELECT conname, pg_get_constraintdef(oid), indisreplident
FROM pg_constraint JOIN pg_index ON indexrelid=conindid
WHERE conrelid='swaps'::regclass AND contype='u'};
migrate(qq{
BEGIN;
SET LOCAL client_min_messages=warning;
SAVEPOINT before_swap;
$replace;
ROLLBACK TO before_swap;
UPDATE swaps SET label='old' WHERE old_id=1;
COMMIT});
both($key, 'swap_key|UNIQUE (old_id)|t', 'rollback retains old identity', 'INDEX-10.swap@rollback');
migrate(qq{
BEGIN;
SET LOCAL client_min_messages=warning;
UPDATE swaps SET label=label||'-key' WHERE old_id=1;
$replace;
UPDATE swaps SET old_id=2, new_id=3 WHERE new_id=2;
COMMIT});
both($key, 'swap_key|UNIQUE (new_id)|t', 'selects the new identity', 'INDEX-10.swap@new');
is($b->query_safe("SELECT 'swap_key'::regclass::oid"), $next_key,
	'INDEX-10.swap@reuse reuses the replacement index');
both('SELECT * FROM swaps ORDER BY new_id', "2|1|two\n2|3|old-key",
	'writes on both sides of the change', 'INDEX-10.swap@writes');
migrate('DELETE FROM swaps WHERE new_id=1');
both('TABLE swaps', '2|3|old-key', 'delete distinguishes duplicate old keys', 'INDEX-10.swap@delete');

# create_table_like.sql: the generated column precedes its input column.
migrate(q{
CREATE TABLE template (id int PRIMARY KEY, total int GENERATED ALWAYS AS (qty*2) STORED,
    qty int DEFAULT 12);
CREATE TABLE cart (LIKE template INCLUDING DEFAULTS INCLUDING GENERATED INCLUDING INDEXES);
SELECT ddlsync.register_table('cart');
INSERT INTO cart(id) VALUES (1),(2);
UPDATE cart SET qty=20 WHERE id=2});
both('SELECT * FROM cart ORDER BY id', "1|24|12\n2|40|20", 'defaults and updates', 'FORM-10.forward@rows');
is($b->query_safe("SELECT to_regclass('template') IS NULL"), 't', 'FORM-10.forward@local no template');

# without_overlaps.sql: test each bad historical value in its own transaction.
migrate(q{
CREATE TABLE stays (room int4range, stay datemultirange);
SELECT ddlsync.register_table('stays');
INSERT INTO stays VALUES ('[1,2)','{[2026-01-01,2026-01-09)}'),
                         ('[1,2)','{[2026-01-09,2026-01-13)}')});
my $add = 'ALTER TABLE stays ADD CONSTRAINT stay_pk PRIMARY KEY(room,stay WITHOUT OVERLAPS)';
rejected(qq{BEGIN; INSERT INTO stays VALUES ('[1,2)','{[2026-01-01,2026-01-05)}'); $add; COMMIT},
	'23P01', 'FORM-11.overlap');
rejected(qq{BEGIN; INSERT INTO stays VALUES ('[3,4)','{}'); $add; COMMIT},
	'23514', 'FORM-11.empty');
migrate(qq{$add; INSERT INTO stays VALUES ('[1,2)','{[2026-01-13,2026-01-21)}')});
both(q{SELECT conperiod, pg_get_constraintdef(oid) FROM pg_constraint
WHERE conrelid='stays'::regclass AND conname='stay_pk'},
	't|PRIMARY KEY (room, stay WITHOUT OVERLAPS)', 'multirange primary key', 'FORM-11.valid@definition');
both('SELECT * FROM stays ORDER BY stay',
	"[1,2)|{[2026-01-01,2026-01-09)}\n[1,2)|{[2026-01-09,2026-01-13)}\n"
	  . "[1,2)|{[2026-01-13,2026-01-21)}", 'adjacent stays', 'FORM-11.valid@rows');

# alter_table.sql: a type rewrite can rebuild the very index being attached.
migrate(q{
CREATE TABLE batches (id int);
SELECT ddlsync.register_table('batches');
INSERT INTO batches VALUES (42),(43);
CREATE UNIQUE INDEX batch_key ON batches(id);
ALTER TABLE batches ADD PRIMARY KEY USING INDEX batch_key, ALTER id TYPE bigint;
UPDATE batches SET id=4000000000 WHERE id=42});
both(q{SELECT pg_typeof(id), id FROM batches ORDER BY id},
	"bigint|43\nbigint|4000000000", 'update through rebuilt primary key', 'MIX-20.attach@update');
both(q{SELECT conname, conindid::regclass, indisvalid FROM pg_constraint
JOIN pg_index ON indexrelid=conindid WHERE conrelid='batches'::regclass AND contype='p'},
	'batch_key|batch_key|t', 'owns a valid index', 'MIX-20.attach@definition');

migrate(q{
CREATE TABLE lines (id int PRIMARY KEY, code int, qty int, price int, old int,
    total int GENERATED ALWAYS AS (qty*price) STORED);
SELECT ddlsync.register_table('lines');
INSERT INTO lines VALUES (1,17,2,3,1);
ALTER TABLE lines ALTER code SET NOT NULL, ALTER code ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 20);
INSERT INTO lines(id,qty,price) VALUES (2,1,4)});
both('SELECT code FROM lines ORDER BY id', "17\n20", 'old and generated values', 'MIX-20.identity@rows');
both(q{
SELECT attnotnull, attidentity, seqstart FROM pg_attribute
JOIN pg_sequence ON seqrelid=pg_get_serial_sequence('lines','code')::regclass
WHERE attrelid='lines'::regclass AND attname='code'},
	't|d|20', 'both nodes use the requested mode and start', 'MIX-20.identity@definition');
migrate(q{
ALTER TABLE lines ALTER code DROP IDENTITY, ALTER code TYPE bigint;
ALTER TABLE lines ALTER qty SET NOT NULL, ALTER price SET NOT NULL});
my $nulls = q{SELECT attname, attnotnull FROM pg_attribute WHERE attrelid='lines'::regclass
AND attname IN ('qty','price') ORDER BY attnum};
both($nulls, "qty|t\nprice|t", 'set two NOT NULL constraints', 'MIX-20.nulls@set');
migrate('ALTER TABLE lines ALTER qty DROP NOT NULL, ALTER price DROP NOT NULL');
both($nulls, "qty|f\nprice|f", 'remove both constraints', 'MIX-20.nulls@drop');
migrate(q{
ALTER TABLE lines ADD CONSTRAINT cost CHECK(price>=0), ALTER price SET NOT NULL;
ALTER TABLE lines ALTER qty SET NOT NULL, ADD CONSTRAINT quantity CHECK(qty>0);
ALTER TABLE lines ALTER price SET DEFAULT 5, DROP CONSTRAINT cost, ADD CONSTRAINT cost CHECK(price>0);
INSERT INTO lines(id,code,qty) VALUES (3,4000000000,2)});
both(q{SELECT code,qty,price,total FROM lines ORDER BY id},
	"17|2|3|6\n20|1|4|4\n4000000000|2|5|10", 'changed default and preserved old values', 'MIX-20.replace@rows');
both(q{SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint
WHERE conrelid='lines'::regclass AND contype='c' ORDER BY conname},
	"cost|CHECK ((price > 0))\nquantity|CHECK ((qty > 0))", 'new checks in both orders', 'MIX-20.replace@checks');
migrate(q{
ALTER TABLE lines DROP COLUMN total, ALTER qty TYPE bigint, ALTER price TYPE bigint,
    ADD COLUMN gross bigint GENERATED ALWAYS AS (qty*price*2) STORED;
ALTER TABLE lines ALTER gross SET EXPRESSION AS (qty*price*3), ADD COLUMN unit text DEFAULT 'each'});
both(q{SELECT gross,unit FROM lines ORDER BY id}, "18|each\n12|each\n30|each",
	'new and replaced expressions recompute existing rows', 'MIX-20.generated@rows');
migrate(q{
ALTER TABLE lines DROP COLUMN gross, DROP COLUMN unit;
ALTER TABLE lines DROP CONSTRAINT quantity, ALTER qty TYPE int;
ALTER TABLE lines ALTER qty TYPE bigint, ADD CONSTRAINT positive CHECK(qty>0);
ALTER TABLE lines ALTER qty TYPE int, ALTER price TYPE int, DROP COLUMN old;
ALTER TABLE lines ALTER qty TYPE bigint, ALTER price TYPE bigint, ALTER id TYPE bigint;
INSERT INTO lines(id,code,qty) VALUES (4000000000,21,2)});
both(q{SELECT pg_typeof(id),pg_typeof(qty),pg_typeof(price),id,code,qty,price FROM lines
WHERE id=4000000000}, 'bigint|bigint|bigint|4000000000|21|2|5',
	'simultaneous type conversions preserve default and new writes', 'MIX-20.rewrite@rows');

# fast_default.sql: distinguish the missing value of an old row from the
# current default. Force a table rewrite before dropping a batch of defaults.
my $initial = join ', ', map { "f$_ int DEFAULT $_" } 1 .. 5;
my $fields = join ', ', map { "f$_" } 1 .. 10;
my $values = "SELECT id,ARRAY[$fields] FROM fees ORDER BY id";
migrate(qq{
CREATE TABLE fees(id int PRIMARY KEY, $initial);
SELECT ddlsync.register_table('fees');
INSERT INTO fees(id) VALUES (1);
ALTER TABLE fees ADD f6 int DEFAULT 6, ADD f7 int DEFAULT 7, ALTER f1 SET DEFAULT 11;
ALTER TABLE fees ADD f8 int DEFAULT 8, ALTER f6 SET DEFAULT 16, ALTER f7 SET DEFAULT 17;
ALTER TABLE fees ADD f9 int DEFAULT 9, ADD f10 int DEFAULT 10, ALTER id TYPE bigint;
ALTER TABLE fees ADD rate int DEFAULT 1, ADD CONSTRAINT rate_check CHECK (rate>0);
INSERT INTO fees(id) VALUES (2)});
my $history = "1|{1,2,3,4,5,6,7,8,9,10}\n2|{11,2,3,4,5,16,17,8,9,10}";
both($values, $history, 'rewrite preserves prior missing values', 'MIX-21.backfill@rows');
my $clear = join ', ', map { "ALTER f$_ DROP DEFAULT" } 1 .. 10;
my $restore = join ', ', map { "ALTER f$_ SET DEFAULT $_" } 1 .. 5;
my $defaults = q{
SELECT string_agg(attname || '=' || pg_get_expr(adbin,adrelid), ',' ORDER BY attnum)
FROM pg_attrdef JOIN pg_attribute ON attrelid=adrelid AND attnum=adnum
WHERE adrelid='fees'::regclass AND attname LIKE 'f%'};
migrate("ALTER TABLE fees $clear; INSERT INTO fees(id) VALUES (3)");
both($defaults, '', 'ten defaults removed', 'MIX-21.defaults@drop');
migrate("ALTER TABLE fees $restore; INSERT INTO fees(id) VALUES (4)");
both($defaults, 'f1=1,f2=2,f3=3,f4=4,f5=5', 'five defaults restored', 'MIX-21.defaults@restore');
both($values, "$history\n3|{NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL}"
	. "\n4|{1,2,3,4,5,NULL,NULL,NULL,NULL,NULL}", 'only future inserts change', 'MIX-21.defaults@rows');
migrate(q{
ALTER TABLE fees DROP f1, DROP f3, DROP f5;
ALTER TABLE fees DROP f2, DROP f4, DROP f6, DROP f8;
UPDATE fees SET rate=2 WHERE id=2});
both('SELECT * FROM fees ORDER BY id', "1|7|9|10|1\n2|17|9|10|2\n3||||1\n4||||1",
	'surviving columns retain order and historical values', 'MIX-21.drop@rows');

my $report = '\i tools/schema.sql';
is($sub->safe_psql('postgres', $report), $pub->safe_psql('postgres', $report),
	'registered tables, columns, keys and indexes agree');
is($b->query_safe('SELECT apply_error_count, sync_table_error_count FROM pg_stat_subscription_stats'),
	'0|0', 'no subscription errors');
$b->quit;
$a->quit;
$sub->stop;
$pub->stop;
done_testing();
