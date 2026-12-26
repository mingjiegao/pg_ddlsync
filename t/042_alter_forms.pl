# Copyright (c) 2026, PostgreSQL Global Development Group

# Distinguish local maintenance, rejected statements and replicated definitions
# for the ALTER TABLE and index forms in the PostgreSQL 19 reference.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'forms', undef, 'WITH (disable_on_error = true)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');
my $marker = 0;

$a->query_safe(q{
SET client_min_messages = warning;
CREATE ACCESS METHOD gist2 TYPE INDEX HANDLER gisthandler;
CREATE ROLE merchant;
GRANT CREATE ON SCHEMA public TO merchant;
CREATE TABLE payments (id int PRIMARY KEY);
GRANT INSERT ON payments TO merchant;
SELECT ddlsync.register_table('payments');
SET ROLE merchant;
CREATE TABLE parent_order (id int PRIMARY KEY);
CREATE TABLE parent_note (note text);
CREATE TABLE parent_code (code int);
CREATE INDEX parent_idx ON parent_order (id);
CREATE TABLE orders (id int PRIMARY KEY, qty int CONSTRAINT required NOT NULL,
                     note text, doc jsonb, pt point, code int,
                     CONSTRAINT positive CHECK (qty > 0));
RESET ROLE;
SELECT ddlsync.register_table('orders');
SET ROLE merchant;
INSERT INTO orders VALUES (1,4,'old','{"ok":true}','(3,4)',NULL)});

sub progress
{
	++$marker;
	$a->query_safe("INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'forms', $marker, shift);
}

sub events
{
	return $pub->safe_psql('postgres', 'SELECT count(*) FROM ddlsync.ddl_channel');
}

# Inspect each setting before resetting it. Comparing only the final states
# would miss an accidental replay of both operations.
sub local_steps
{
	my ($id, $object, $probe, @steps) = @_;
	my $before = events();
	my $remote = $b->query_safe($probe);
	my $n = 0;
	for my $step (@steps)
	{
		++$n;
		my ($action, $value) = @$step;
		$a->query_safe("$object $action");
		progress();
		is($a->query_safe($probe), $value, "$id\@step$n-pub $action on publisher");
		is($b->query_safe($probe), $remote, "$id\@step$n-sub $action stays local");
	}
	is(events(), $before, "$id\@events no DDL sent");
}

progress();
my $table = 'ALTER TABLE orders';
my $col = "$table ALTER COLUMN note";
my $attr = q{FROM pg_attribute WHERE attrelid='orders'::regclass AND attname='note'};
my $rel = q{FROM pg_class WHERE oid='orders'::regclass};
local_steps('AMEND-01.options', $col,
	"SELECT 'n_distinct=100' = ANY(attoptions) $attr",
	['SET (n_distinct=100)', 't'], ['RESET (n_distinct)', 'f']);
local_steps('AMEND-01.storage', $col, "SELECT attstorage $attr",
	['SET STORAGE PLAIN', 'p'], ['SET STORAGE EXTENDED', 'x'],
	['SET STORAGE MAIN', 'm'], ['SET STORAGE EXTERNAL', 'e'], ['SET STORAGE DEFAULT', 'x']);
local_steps('AMEND-01.storage-pair', $table,
	q{SELECT string_agg(attstorage, '' ORDER BY attnum) FROM pg_attribute
	  WHERE attrelid='orders'::regclass AND attname IN ('note','doc')},
	['ALTER note SET STORAGE MAIN, ALTER doc SET STORAGE EXTERNAL', 'me'],
	['ALTER note SET STORAGE DEFAULT, ALTER doc SET STORAGE DEFAULT', 'xx']);
local_steps('AMEND-01.statistics', $col, "SELECT attstattarget $attr",
	['SET STATISTICS 150', '150'], ['SET STATISTICS DEFAULT', '']);
local_steps('AMEND-01.compression', $col, "SELECT attcompression $attr",
	['SET COMPRESSION pglz', 'p'], ['SET COMPRESSION DEFAULT', '']);
local_steps('AMEND-01.fillfactor', $table, "SELECT reloptions $rel",
	['SET (fillfactor=75)', '{fillfactor=75}'], ['RESET (fillfactor)', '']);
local_steps('AMEND-01.cluster', $table,
	q{SELECT indisclustered FROM pg_index WHERE indexrelid='orders_pkey'::regclass},
	['CLUSTER ON orders_pkey', 't'], ['SET WITHOUT CLUSTER', 'f']);
local_steps('AMEND-01.compatibility', $table, "SELECT relpersistence $rel",
	['SET LOGGED', 'p'], ['SET WITHOUT OIDS', 'p']);
local_steps('AMEND-01.rls', $table, "SELECT relrowsecurity, relforcerowsecurity $rel",
	['ENABLE ROW LEVEL SECURITY', 't|f'], ['FORCE ROW LEVEL SECURITY', 't|t'],
	['NO FORCE ROW LEVEL SECURITY', 't|f'], ['DISABLE ROW LEVEL SECURITY', 'f|f']);

$a->query_safe(q{
CREATE FUNCTION keep_row() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON orders FOR EACH ROW EXECUTE FUNCTION keep_row();
CREATE RULE rr AS ON UPDATE TO orders DO ALSO NOTHING});
my $trigger = q{SELECT tgenabled FROM pg_trigger WHERE tgrelid='orders'::regclass AND tgname='tr'};
my $rule = q{SELECT ev_enabled FROM pg_rewrite WHERE ev_class='orders'::regclass AND rulename='rr'};
local_steps('AMEND-01.all', $table, $trigger,
	['DISABLE TRIGGER ALL', 'D'], ['ENABLE TRIGGER ALL', 'O'],
	['DISABLE TRIGGER USER', 'D'], ['ENABLE TRIGGER USER', 'O']);
for my $spec (['trigger', 'TRIGGER tr', $trigger], ['rule', 'RULE rr', $rule])
{
	my ($key, $object, $probe) = @$spec;
	local_steps("AMEND-01.$key", $table, $probe,
		["DISABLE $object", 'D'], ["ENABLE $object", 'O'],
		["ENABLE REPLICA $object", 'R'], ["ENABLE ALWAYS $object", 'A']);
}
local_steps('AMEND-01.retry', $col, "SELECT attidentity, attgenerated $attr",
	['DROP EXPRESSION IF EXISTS', '|'], ['DROP IDENTITY IF EXISTS', '|']);

# Use the automatically chosen name on the subscriber as well. For each
# index, compare the complete definition, including ordering and options.
for my $spec (
	['unnamed', 'CREATE INDEX ON ONLY orders (note,id)', 'orders_note_id_idx'],
	['cover', q{CREATE INDEX cover ON orders (note COLLATE "C" text_pattern_ops DESC NULLS LAST,
	             id ASC NULLS FIRST) INCLUDE (qty) WITH (fillfactor=80) WHERE qty > 0}],
	['inverted', 'CREATE INDEX inverted ON orders USING gin (doc jsonb_path_ops)'],
	['spatial', 'CREATE INDEX spatial ON orders USING gist (pt)'],
	['rtree', 'CREATE INDEX legacy ON orders USING rtree (pt) INCLUDE (qty)', 'legacy'],
	['spgist', 'CREATE INDEX spgist ON orders USING spgist (pt)'],
	['summary', q{CREATE INDEX summary ON orders USING brin
	              (qty int4_minmax_multi_ops(values_per_range=32)) WITH (pages_per_range=16)}],
	['expr', 'CREATE INDEX expr ON orders (lower(note))'],
	['singleton', 'CREATE UNIQUE INDEX singleton ON orders (code) NULLS NOT DISTINCT'])
{
	my ($key, $sql, $name) = @$spec;
	$name //= $key;
	$a->query_safe($sql);
	progress();
	my $def = "SELECT pg_get_indexdef('$name'::regclass)";
	is($b->query_safe($def), $a->query_safe($def), "INDEX-01.$key\@definition index definition");
}
for my $node ($pub, $sub)
{
	my ($rc, undef, $err) = $node->psql('postgres', 'INSERT INTO orders (id,qty) VALUES (2,3)');
	isnt($rc, 0, 'second NULL rejected');
	like($err, qr/duplicate key.*singleton/, 'INDEX-01.singleton@unique-' . $node->name . ' rejects a second NULL');
}

local_steps('INDEX-02.options', 'ALTER INDEX expr',
	q{SELECT reloptions FROM pg_class WHERE oid='expr'::regclass},
	['SET (fillfactor=70)', '{fillfactor=70}'], ['RESET (fillfactor)', '']);
local_steps('INDEX-02.statistics', 'ALTER INDEX expr',
	q{SELECT attstattarget FROM pg_attribute WHERE attrelid='expr'::regclass AND attnum=1},
	['ALTER COLUMN 1 SET STATISTICS 250', '250'], ['ALTER COLUMN 1 SET STATISTICS DEFAULT', '']);
local_steps('INDEX-02.dependency', 'ALTER INDEX expr', q{
SELECT count(*) FROM pg_depend WHERE classid='pg_class'::regclass AND objid='expr'::regclass
AND refclassid='pg_extension'::regclass AND deptype='x'},
	['DEPENDS ON EXTENSION plpgsql', '1'], ['NO DEPENDS ON EXTENSION plpgsql', '0']);

# A native RESTRICT failure must also leave all definitions intact.
my $snapshot = q{
SELECT amname, relpersistence FROM pg_class c JOIN pg_am a ON a.oid=c.relam WHERE c.oid='orders'::regclass;
SELECT count(*) FROM pg_inherits WHERE inhrelid='orders'::regclass;
SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint
WHERE conrelid='orders'::regclass ORDER BY conname;
SELECT indexdef FROM pg_indexes WHERE schemaname='public' AND tablename='orders' ORDER BY indexname;
SELECT * FROM orders ORDER BY id};
my $before = $a->query_safe($snapshot);
my $count = events();
for my $spec (
	['MIX-19.identity', "$table ADD COLUMN seq int NOT NULL, ALTER seq ADD GENERATED ALWAYS AS IDENTITY",
	 qr/column "seq".*separate ALTER TABLE statements/s],
	['MIX-19.mode', "$table ADD COLUMN seq int GENERATED BY DEFAULT AS IDENTITY, ALTER seq SET GENERATED ALWAYS",
	 qr/adding serial or IDENTITY column/],
	['MIX-19.options', "$table ADD COLUMN seq int NOT NULL, ALTER seq ADD GENERATED ALWAYS AS IDENTITY, ALTER seq SET INCREMENT 10"],
	['MIX-19.persistence', "$table SET UNLOGGED, ALTER qty ADD GENERATED ALWAYS AS IDENTITY"],
	['MIX-19.expression', "$table ADD COLUMN total int GENERATED ALWAYS AS (qty*2) STORED, ALTER total SET EXPRESSION AS (qty*3)",
	 qr/column "total".*separate ALTER TABLE statements/s],
	['MIX-19.inherit', "$table INHERIT parent_order, INHERIT parent_note, INHERIT parent_code"],
	['MIX-19.method', "$table SET ACCESS METHOD heap, SET ACCESS METHOD DEFAULT"],
	['MIX-19.constraint', "$table ALTER CONSTRAINT required NO INHERIT, ALTER CONSTRAINT required INHERIT"],
	['AMEND-02.heap', "$table SET ACCESS METHOD heap"],
	['AMEND-02.default', "$table SET ACCESS METHOD DEFAULT"],
	['AMEND-02.inherit', "$table INHERIT parent_order"],
	['AMEND-02.detach', "$table NO INHERIT parent_order"],
	['AMEND-02.deferrable', "$table ALTER CONSTRAINT orders_pkey DEFERRABLE"],
	['AMEND-02.enforced', "$table ALTER CONSTRAINT positive NOT ENFORCED"],
	['AMEND-02.named', "$table ALTER CONSTRAINT required NO INHERIT"],
	['AMEND-02.foreign', "$table ADD FOREIGN KEY (id) REFERENCES parent_order(id) NOT VALID"],
	['AMEND-02.cascade', "$table DROP CONSTRAINT positive CASCADE"],
	['INDEX-03.options', 'ALTER INDEX orders_pkey ALTER COLUMN id SET (n_distinct=100)',
	 qr/operation is not supported for indexes/],
	['INDEX-03.opclass', 'CREATE INDEX missing_class ON orders USING gist2(pt)',
	 qr/no default operator class.*gist2/],
	['INDEX-03.tablespace', 'CREATE INDEX placed ON orders(qty) TABLESPACE pg_default'],
	['INDEX-03.multiple', 'DROP INDEX spatial, summary'],
	['INDEX-03.mixed', 'DROP INDEX parent_idx, summary'],
	['INDEX-03.constraint', 'DROP INDEX orders_pkey RESTRICT', qr/constraint .* requires it/])
{
	my ($id, $ddl, $reason) = @$spec;
	my ($rc, undef, $err) = $pub->psql('postgres', "SET ROLE merchant; $ddl");
	isnt($rc, 0, "$id\@refused rejected");
	like($err, $reason // qr/unsupported DDL.*orders/, "$id\@error diagnostic");
	progress("$id\@progress later payment arrives once");
	is(events(), $count, "$id\@events no event");
	is($a->query_safe($snapshot), $before, "$id\@unchanged-pub original definition and row");
	is($b->query_safe($snapshot), $before, "$id\@unchanged-sub original definition and row");
}
is($a->query_safe("SELECT to_regclass('parent_idx') IS NOT NULL"), 't',
	'INDEX-03.mixed@survives the unmanaged index survives');

$a->query_safe('DROP INDEX IF EXISTS summary RESTRICT');
progress();
my %sessions = (pub => $a, sub => $b);
for my $side (qw(pub sub))
{
	is($sessions{$side}->query_safe("SELECT to_regclass('summary') IS NULL"), 't',
		"INDEX-04.retry\@drop-$side dropped the expected index");
}
$count = events();
$a->query_safe(q{
ALTER INDEX IF EXISTS summary RENAME TO unused;
DROP INDEX IF EXISTS summary;
CREATE INDEX IF NOT EXISTS inverted ON orders (qty)});
progress();
is(events(), $count, 'INDEX-04.retry@events skipped statements emit nothing');
for my $side (qw(pub sub))
{
	like($sessions{$side}->query_safe("SELECT pg_get_indexdef('inverted'::regclass)"), qr/USING gin/,
		"INDEX-04.retry\@preserve-$side retains the original index");
}

my $local = "SELECT to_regclass('local_qty') IS NOT NULL";
my $sub_events = $b->query_safe('SELECT count(*) FROM ddlsync.ddl_channel');
$b->query_safe('SET pg_ddlsync.allow_subscriber_ddl = on');
$b->query_safe('CREATE INDEX CONCURRENTLY local_qty ON orders (qty)');
is($b->query_safe($local), 't', 'INDEX-04.concurrent@create creates a local index');
is($a->query_safe($local), 'f', 'INDEX-04.concurrent@unchanged leaves publisher unchanged');
$b->query_safe('DROP INDEX CONCURRENTLY local_qty');
$b->query_safe('RESET pg_ddlsync.allow_subscriber_ddl');
is($b->query_safe($local), 'f', 'INDEX-04.concurrent@drop removes the local index');
is($b->query_safe('SELECT count(*) FROM ddlsync.ddl_channel'), $sub_events,
	'INDEX-04.concurrent@events no local events');

$a->query_safe(q{
ALTER TABLE orders ADD COLUMN total int GENERATED ALWAYS AS (qty*2) VIRTUAL;
ALTER TABLE orders ALTER COLUMN total SET EXPRESSION AS (qty*3);
ALTER TABLE orders ADD CONSTRAINT pending CHECK (qty<1) NOT ENFORCED;
INSERT INTO orders(id,qty,note,code) VALUES (2,5,'new',7)});
progress();
for my $side (qw(pub sub))
{
	my $session = $sessions{$side};
	is($session->query_safe('SELECT id,qty,note,total FROM orders ORDER BY id'),
		"1|4|old|12\n2|5|new|15", "AMEND-03.virtual\@rows-$side recomputes old and new rows");
	is($session->query_safe(q{SELECT conenforced, (SELECT count(*) FROM orders WHERE qty>=1) FROM pg_constraint
WHERE conrelid='orders'::regclass AND conname='pending'}),
		'f|2', "AMEND-03.pending\@violations-$side records the check but permits both violating rows");
}

$a->query_safe(q{
CREATE TABLE leases (id int PRIMARY KEY, grp int4range, during daterange);
RESET ROLE;
SELECT ddlsync.register_table('leases');
SET ROLE merchant;
INSERT INTO leases VALUES (1,'[1,2)','[2026-01-01,2026-01-08)');
ALTER TABLE leases ADD CONSTRAINT slots UNIQUE (grp, during WITHOUT OVERLAPS);
INSERT INTO leases VALUES (2,'[1,2)','[2026-01-08,2026-01-10)')});
progress();
for my $node ($pub, $sub)
{
	is($node->safe_psql('postgres', 'SELECT id FROM leases ORDER BY id'),
		"1\n2", 'AMEND-03.period@adjacent-' . $node->name . ' retains adjacent bookings');
	my ($rc, undef, $err) = $node->psql('postgres',
		q{INSERT INTO leases VALUES (3,'[1,2)','[2026-01-07,2026-01-10)')});
	isnt($rc, 0, 'overlapping booking rejected');
	like($err, qr/conflicting key.*slots/, 'AMEND-03.period@overlap-' . $node->name . ' rejects overlapping bookings');
}

$a->quit;
$b->quit;
$sub->stop;
$pub->stop;
done_testing();
