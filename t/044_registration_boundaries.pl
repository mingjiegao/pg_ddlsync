# Copyright (c) 2026, PostgreSQL Global Development Group

# Registration rules must hold even for changes made through another table.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $type = 'CREATE TYPE payload AS (id int, tag text)';
my $pub = node('pub', "$type; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $type);
subscribe($pub, $sub, 'bounds', undef, 'WITH (disable_on_error = true)');

sub publish { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }

my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
sub rejected
{
	my ($id, $sql, $error, $variant) = @_;
	my $check = $id . '@' . (defined $variant ? "$variant-" : '');
	my $before = publish($events);
	my ($rc, undef, $err) = $pub->psql('postgres', $sql);
	ok($rc && $err =~ $error, $check . 'error expected refusal') or diag($err);
	is(publish($events), $before, $check . 'events no event after rejection');
}

for my $variant (qw(key plain))
{
	my $key = $variant eq 'key' ? '(id WITH OPTIONS NOT NULL, PRIMARY KEY (id))' : '';
	my $table = "typed_$variant";
	publish("CREATE TABLE $table OF payload $key");
	rejected("BOUND-01.$variant", "SELECT ddlsync.register_table('$table')",
		qr/typed table "public.$table" is not supported/);
	is(publish("SELECT count(*) FROM ddlsync.managed_tables WHERE relid='$table'::regclass"),
		'0', "BOUND-01.$variant\@registry rejected typed table is not registered");
}

# A matching column list on an existing target is insufficient as well.
target('CREATE TABLE typed_key OF payload (PRIMARY KEY (id))');
my $offset = -s $sub->logfile;
publish(q{
ALTER TABLE typed_key NOT OF;
SELECT ddlsync.register_table('typed_key');
INSERT INTO typed_key VALUES (1,'first')});
$sub->wait_for_log(qr/typed table "public.typed_key" is not supported/, $offset);
$sub->poll_query_until('postgres',
	"SELECT NOT subenabled FROM pg_subscription WHERE subname='bounds'")
  or die 'subscription did not stop';
is(target(q{
SELECT (SELECT count(*) FROM ddlsync.managed_tables), count(*) FROM typed_key}),
	'0|0', 'BOUND-01.target@blocked no registration or later write before repair');
target('ALTER TABLE typed_key NOT OF; ALTER SUBSCRIPTION bounds ENABLE');
$pub->wait_for_catchup('bounds');
is(target('TABLE typed_key'), '1|first', 'BOUND-01.target@resumed repair releases the queued row once');
for my $action ('OF payload', 'NOT OF')
{
	rejected('BOUND-01.alter', "ALTER TABLE typed_key $action", qr/unsupported DDL.*typed_key/,
		$action eq 'NOT OF' ? 'detach' : 'attach');
}

publish(q{
ALTER TABLE typed_key ADD COLUMN detail payload;
INSERT INTO typed_key VALUES (2,'second',ROW(7,'ok'))});
$pub->wait_for_catchup('bounds');
is(target('SELECT (detail).tag FROM typed_key WHERE id=2'), 'ok',
	'BOUND-01.column@write composite columns remain supported');

# A registered table must remain standalone even when the named target
# is an unregistered partition root or an ordinary inheritance child.
publish(q{
CREATE TABLE items(id int NOT NULL);
SELECT ddlsync.register_table('items');
CREATE TABLE regions(id int NOT NULL) PARTITION BY RANGE(id);
CREATE TABLE other(id int NOT NULL);
CREATE FOREIGN DATA WRAPPER dummy;
CREATE SERVER dummy FOREIGN DATA WRAPPER dummy;
CREATE FOREIGN TABLE pending_ext(id int NOT NULL) SERVER dummy;
CREATE TABLE pending(id int NOT NULL)});
$pub->wait_for_catchup('bounds');
for my $spec (
	['attach', 'ALTER TABLE regions ATTACH PARTITION items FOR VALUES FROM (1) TO (10)'],
	['create', 'CREATE TABLE new_child () INHERITS (other, items)'],
	['nested', 'CREATE SCHEMA archive CREATE TABLE old_items () INHERITS (public.items)'],
	['foreign', 'CREATE FOREIGN TABLE ext_items () INHERITS (items) SERVER dummy'],
	['foreign-alter', 'ALTER FOREIGN TABLE pending_ext INHERIT items'],
	['inherit', 'ALTER TABLE pending INHERIT items'])
{
	my $id = "BOUND-02.$spec->[0]";
	rejected($id, $spec->[1], qr/unsupported DDL.*items/);
	is(publish(q{
SELECT to_regclass('new_child') IS NULL
    AND to_regclass('ext_items') IS NULL AND to_regnamespace('archive') IS NULL, count(*) FROM pg_inherits
WHERE inhparent='items'::regclass OR inhrelid='items'::regclass}),
		't|0', "$id\@unchanged neither a child nor a link survives rejection");
}

# Unregistered tables can still be attached and detached, including indexes.
publish(q{
CREATE TABLE IF NOT EXISTS pending () INHERITS (items);
ALTER TABLE pending INHERIT other;
ALTER TABLE pending NO INHERIT other;
ALTER TABLE regions ATTACH PARTITION pending FOR VALUES FROM (1) TO (10);
CREATE INDEX regions_idx ON ONLY regions(id);
CREATE INDEX pending_idx ON pending(id);
ALTER INDEX regions_idx ATTACH PARTITION pending_idx});
is(publish(q{SELECT count(*) FROM pg_inherits
WHERE inhparent IN ('regions'::regclass, 'regions_idx'::regclass)}),
	'2', 'BOUND-02.local@attach unrelated table and index attachments work');
publish('ALTER TABLE regions DETACH PARTITION pending');
is(publish(q{SELECT relispartition FROM pg_class WHERE oid='pending'::regclass}),
	'f', 'BOUND-02.local@detach ordinary detach works');
publish('ALTER TABLE regions ATTACH PARTITION pending FOR VALUES FROM (1) TO (10)');
rejected('BOUND-02.finalize', 'ALTER TABLE regions DETACH PARTITION pending FINALIZE',
	qr/cannot complete detaching partition/);
publish('ALTER TABLE regions DETACH PARTITION pending CONCURRENTLY');
is(publish(q{SELECT relispartition FROM pg_class WHERE oid='pending'::regclass}),
	'f', 'BOUND-02.concurrent@detach native concurrent detach completes');

# relhassubclass can remain true after the last child leaves.
publish(q{
CREATE TABLE former(id int PRIMARY KEY);
CREATE TABLE child_one() INHERITS (former);
CREATE TABLE child_two() INHERITS (former);
DROP TABLE child_one});
rejected('BOUND-05.remaining', "SELECT ddlsync.register_table('former')",
	qr/without inheritance or partitioning/);
publish(q{
ALTER TABLE child_two NO INHERIT former;
SELECT ddlsync.register_table('former');
CREATE TABLE IF NOT EXISTS child_two() INHERITS (former);
ALTER TABLE former ADD COLUMN qty int DEFAULT 3;
ALTER TABLE child_two ADD COLUMN qty int;
INSERT INTO former VALUES (1)});
$pub->wait_for_catchup('bounds');
is(target('TABLE former'), '1|3', 'BOUND-05.detached@write former parent registers immediately');
rejected('BOUND-05.relink', 'ALTER TABLE child_two INHERIT former',
	qr/unsupported DDL.*former/);

# Hold a snapshot that has seen the partition. The first detach phase
# commits, then the second waits for the reader and can be interrupted.
publish('ALTER TABLE regions ATTACH PARTITION pending FOR VALUES FROM (1) TO (10)');
my $reader = $pub->background_psql('postgres');
$reader->query_safe('BEGIN; SELECT count(*) FROM regions');
{
	local $ENV{PGOPTIONS} = '-c lock_timeout=500ms';
	rejected('BOUND-02.interrupt', 'ALTER TABLE regions DETACH PARTITION pending CONCURRENTLY',
		qr/lock timeout/);
}
is(publish(q{SELECT inhdetachpending FROM pg_inherits
WHERE inhrelid='pending'::regclass}), 't', 'BOUND-02.interrupt@pending first phase has committed');
$reader->query_safe('COMMIT');
$reader->quit;
publish('ALTER TABLE regions DETACH PARTITION pending FINALIZE');
is(publish(q{SELECT relispartition, EXISTS (SELECT 1 FROM pg_inherits WHERE inhrelid=c.oid)
FROM pg_class c WHERE oid='pending'::regclass}), 'f|f',
	'BOUND-02.resume@detached finalization removes the remaining partition link');

publish(q{
ALTER TABLE items ADD COLUMN qty int DEFAULT 3;
INSERT INTO items(id) VALUES (11);
CREATE INDEX items_idx ON items(qty);
SET allow_in_place_tablespaces = on;
CREATE TABLESPACE hot LOCATION ''});
$pub->wait_for_catchup('bounds');
my $before = publish($events);
my $storage = q{SELECT relname, reltablespace <> 0 FROM pg_class
WHERE oid IN ('items'::regclass,'items_idx'::regclass) ORDER BY relname};
publish(q{
ALTER TABLE items SET TABLESPACE hot;
ALTER INDEX items_idx SET TABLESPACE hot});
$pub->wait_for_catchup('bounds');
is(publish($storage), "items|t\nitems_idx|t", 'BOUND-03.single@pub both objects moved');
is(target($storage), "items|f\nitems_idx|f", 'BOUND-03.single@sub target retains its own placement');
publish(q{
ALTER TABLE ALL IN TABLESPACE hot OWNED BY CURRENT_USER SET TABLESPACE pg_default NOWAIT;
ALTER INDEX ALL IN TABLESPACE hot SET TABLESPACE pg_default NOWAIT});
$pub->wait_for_catchup('bounds');
is(publish($storage), "items|f\nitems_idx|f", 'BOUND-03.all@pub objects moved back');
is(target($storage), "items|f\nitems_idx|f", 'BOUND-03.all@sub target retains its own placement');
is(publish($events), $before, 'BOUND-03.all@events tablespace moves produce no events');
publish(q{
ALTER TABLE items RENAME qty TO units;
INSERT INTO items VALUES (12,9)});
$pub->wait_for_catchup('bounds');
is(target('SELECT id,units FROM items ORDER BY id'), "11|3\n12|9",
	'BOUND-03.all@write after local moves a migration and both rows arrive');

# Shared dependencies can remove a column, just its default, a CHECK or
# an expression index. An unrelated dependent object must survive errors.
my $deps = q{
CREATE DOMAIN amount AS integer;
CREATE TYPE state AS ENUM ('open','closed');
CREATE FUNCTION tax(int) RETURNS int LANGUAGE SQL IMMUTABLE RETURN $1+1;
CREATE FUNCTION price() RETURNS int LANGUAGE SQL IMMUTABLE RETURN 8;
CREATE FUNCTION positive(int) RETURNS bool LANGUAGE SQL IMMUTABLE RETURN $1 > 0;
CREATE FUNCTION bucket(int) RETURNS int LANGUAGE SQL IMMUTABLE RETURN $1/10;
CREATE COLLATION local_c FROM "C"};
target($deps);
publish(qq{
$deps;
CREATE ROLE type_owner;
ALTER DOMAIN amount OWNER TO type_owner;
CREATE UNLOGGED TABLE local_sales(id int, total amount);
CREATE TABLE sales(id int PRIMARY KEY, total amount DEFAULT price(),
    status state, code text COLLATE local_c,
    cost int GENERATED ALWAYS AS (tax(total)) STORED,
    CHECK (positive(id)));
CREATE INDEX by_bucket ON sales(bucket(id));
CREATE TABLE returns(id int PRIMARY KEY, refund amount);
SELECT ddlsync.register_table('sales');
SELECT ddlsync.register_table('returns');
INSERT INTO sales(id,status) VALUES (1,'open')});
$pub->wait_for_catchup('bounds');
for my $spec (
	['domain', 'DOMAIN amount'], ['enum', 'TYPE state'],
	['generated', 'FUNCTION tax(int)'], ['default', 'FUNCTION price()'],
	['check', 'FUNCTION positive(int)'], ['index', 'FUNCTION bucket(int)'],
	['collation', 'COLLATION local_c'])
{
	rejected("BOUND-04.$spec->[0]", "DROP $spec->[1] CASCADE",
		qr/unsupported DDL.*(sales|returns)/);
}
rejected('BOUND-04.owner', 'DROP OWNED BY type_owner CASCADE', qr/unsupported DDL.*(sales|returns)/);
my ($rc, undef, $err) = $sub->psql('postgres', 'DROP FUNCTION price() CASCADE');
isnt($rc, 0, 'subscriber cannot drop a replicated default');
like($err, qr/cannot locally modify.*sales/, 'BOUND-04.subscriber@error guarded on the target');

# Catch an error and perform another DROP in the same backend.
publish(q{
DO $$
BEGIN
    DROP DOMAIN amount CASCADE;
    RAISE EXCEPTION 'unexpected success';
EXCEPTION WHEN feature_not_supported THEN NULL;
END $$;
CREATE DOMAIN unused AS int;
ALTER TABLE local_sales ADD COLUMN scratch unused;
DROP DOMAIN unused CASCADE;
INSERT INTO local_sales VALUES (2,9);
ALTER TABLE sales ADD COLUMN details text DEFAULT 'kept';
INSERT INTO sales(id,status) VALUES (2,'closed');
INSERT INTO returns VALUES (3,10)});
is(publish('TABLE local_sales'), '2|9', 'BOUND-04.rollback@local only the unrelated drop commits');
$pub->wait_for_catchup('bounds');
for my $n ($pub, $sub)
{
	is($n->safe_psql('postgres', q{
SELECT id,total,status,cost,details FROM sales ORDER BY id;
SELECT * FROM returns;
SELECT to_regclass('by_bucket') IS NOT NULL, count(*) FROM pg_constraint
WHERE conrelid='sales'::regclass AND contype='c'}),
		"1|8|open|9|kept\n2|8|closed|9|kept\n3|10\nt|1",
		'BOUND-04.rollback@rows-' . $n->name . ' dependencies and subsequent changes');
}

# Dropping an unregistered column or key can remove a registered default.
my $donor = 'CREATE TABLE donor(id serial, k int CONSTRAINT donor_key UNIQUE)';
target($donor);
publish(qq{
$donor;
CREATE TABLE receipts(id int PRIMARY KEY DEFAULT nextval('donor_id_seq'),
    src regclass DEFAULT 'donor_key');
SELECT ddlsync.register_table('receipts')});
$pub->wait_for_catchup('bounds');
rejected('BOUND-06.column', 'ALTER TABLE donor DROP COLUMN id CASCADE',
	qr/unsupported DDL.*receipts/);
rejected('BOUND-06.key', 'ALTER TABLE donor DROP CONSTRAINT donor_key CASCADE',
	qr/unsupported DDL.*receipts/);
($rc, undef, $err) = $sub->psql('postgres', 'ALTER TABLE donor DROP COLUMN id CASCADE');
isnt($rc, 0, 'subscriber cannot indirectly drop a managed default');
like($err, qr/cannot locally modify.*receipts/, 'BOUND-06.target@error identifies the affected table');
publish(q{
CREATE TABLE scratch(id serial);
CREATE TABLE scratch_ref(id int DEFAULT nextval('scratch_id_seq'));
ALTER TABLE scratch DROP COLUMN id CASCADE;
ALTER TABLE receipts ADD COLUMN qty int DEFAULT 4;
INSERT INTO receipts DEFAULT VALUES});
is(publish(q{SELECT atthasdef FROM pg_attribute
WHERE attrelid='scratch_ref'::regclass AND attname='id'}),
	'f', 'BOUND-06.local@default unrelated cascade still removes a local default');
$pub->wait_for_catchup('bounds');
for my $n ($pub, $sub)
{
	is($n->safe_psql('postgres', q{
SELECT count(*) FROM pg_attrdef WHERE adrelid='receipts'::regclass;
TABLE receipts}), "3\n1|donor_key|4", 'BOUND-06.local@rows-' . $n->name . ' defaults and later writes');
}

# A column expression in CREATE TABLE cannot name the index created later.
my $indexed = q{
CREATE TABLE labels(id int PRIMARY KEY, src regclass);
ALTER TABLE labels ALTER src SET DEFAULT 'labels_pkey'::regclass};
my $generated = q{
ALTER TABLE labels DROP COLUMN refs;
CREATE INDEX labels_src ON labels(src);
ALTER TABLE labels ADD COLUMN valid boolean GENERATED ALWAYS AS
    ('labels_src'::regclass IS NOT NULL) STORED};
publish($indexed);
rejected('IDX-05.default', "SELECT ddlsync.register_table('labels')",
	qr/column expression references index "labels_pkey"/);
publish(q{
ALTER TABLE labels ALTER src DROP DEFAULT, ADD COLUMN refs regclass[] DEFAULT '{NULL,labels_pkey}'});
rejected('IDX-05.array', "SELECT ddlsync.register_table('labels')",
	qr/column expression references index "labels_pkey"/);
publish($generated);
rejected('IDX-05.generated', "SELECT ddlsync.register_table('labels')",
	qr/column expression references index "labels_src"/);

# A populated source uses a pre-existing copy, with no CREATE TABLE to order.
publish(q{
ALTER TABLE labels DROP COLUMN valid;
SELECT ddlsync.register_table('labels');
ALTER TABLE labels ADD COLUMN valid boolean GENERATED ALWAYS AS
    ('labels_src'::regclass IS NOT NULL) STORED;
INSERT INTO labels(id) VALUES (1);
SELECT ddlsync.refresh_table('labels');
SELECT ddlsync.unregister_table('labels');
SELECT ddlsync.register_table('labels');
INSERT INTO labels(id) VALUES (2);
CREATE TABLE parcels(id int PRIMARY KEY, src regclass,
    matched boolean GENERATED ALWAYS AS (false) STORED);
CREATE UNIQUE INDEX original_key ON parcels(id);
ALTER TABLE parcels ADD CONSTRAINT a_check CHECK ('original_key'::regclass IS NOT NULL);
COMMENT ON CONSTRAINT a_check ON parcels IS 'kept';
SELECT ddlsync.register_table('parcels')});
$pub->wait_for_catchup('bounds');
is(target('TABLE labels ORDER BY id'), "1||t\n2||t",
	'IDX-05.populated@rows registration and refresh retain existing dependencies');
is(target(q{SELECT obj_description(oid, 'pg_constraint') FROM pg_constraint
WHERE conrelid='parcels'::regclass AND conname='a_check'}), 'kept',
	'IDX-05.check@comment creates the index before its dependent CHECK and comment');

# The domain default is injected into ADD COLUMN only if no override is present.
my $domain = q{CREATE DOMAIN key_ref AS regclass DEFAULT 'original_key'::regclass};
publish($domain);
target($domain);
rejected('IDX-05.early', q{ALTER TABLE parcels
    ADD CONSTRAINT renamed UNIQUE USING INDEX original_key,
    ADD COLUMN ref regclass DEFAULT 'original_key'::regclass},
	qr/column expression references index "renamed"/);
# A rewrite may appear before the attachment in the input list. Its
# deparsed expression already contains the final index name.
rejected('IDX-05.rewrite', q{ALTER TABLE parcels
    ALTER matched SET EXPRESSION AS (src IS NOT DISTINCT FROM 'original_key'::regclass),
    ADD CONSTRAINT renamed UNIQUE USING INDEX original_key},
	qr/column expression references index "renamed"/);
rejected('IDX-05.domain', q{ALTER TABLE parcels
    ADD COLUMN ref key_ref, ADD CONSTRAINT renamed UNIQUE USING INDEX original_key},
	qr/column expression references index "renamed"/);
for my $type ('regclass', 'key_ref')
{
	rejected('IDX-05.array', qq{ALTER TABLE parcels
    ADD COLUMN refs ${type}[] DEFAULT '{NULL,parcels_pkey,original_key}',
    ADD CONSTRAINT renamed UNIQUE USING INDEX original_key},
		qr/column expression references index "renamed"/, $type eq 'key_ref' ? 'domain' : 'plain');
}
publish(q{
ALTER TABLE parcels ADD CONSTRAINT renamed UNIQUE USING INDEX original_key,
    ADD COLUMN override_ref key_ref DEFAULT 'parcels_pkey'::regclass,
    ALTER src SET DEFAULT 'renamed'::regclass;
INSERT INTO parcels(id) VALUES (1);
ALTER TABLE parcels ADD COLUMN ref key_ref, ADD COLUMN refs regclass[] DEFAULT '{NULL,renamed}';
ALTER TABLE parcels ALTER matched SET EXPRESSION AS (src IS NOT DISTINCT FROM 'renamed'::regclass);
ALTER TABLE parcels ADD CONSTRAINT z_key UNIQUE(id),
    ALTER src SET DEFAULT 'z_key'::regclass,
    ADD CONSTRAINT b_check CHECK ('z_key'::regclass IS NOT NULL);
INSERT INTO parcels(id) VALUES (2)});
$pub->wait_for_catchup('bounds');
for my $n ($pub, $sub)
{
	is($n->safe_psql('postgres', 'SELECT DISTINCT override_ref,ref,refs FROM parcels'),
		'parcels_pkey|renamed|{NULL,renamed}', 'IDX-05.domain@override-' . $n->name . ' override and later backfill');
	is($n->safe_psql('postgres', 'SELECT id,src,matched FROM parcels ORDER BY id'), "1|renamed|t\n2|z_key|f",
		'IDX-05.alter@rows-' . $n->name . ' resolves defaults after attachment and index creation');
}

$sub->stop;
$pub->stop;
done_testing();
