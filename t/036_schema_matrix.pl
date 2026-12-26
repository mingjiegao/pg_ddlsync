# Copyright (c) 2026, PostgreSQL Global Development Group

# Each TEST_MATRIX.md schema case gets a fresh namespace. The owner migrates
# the table, while only the administrator calls the registration functions.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe check_payment);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'grid', undef, 'WITH (disable_on_error = true)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');
my $marker = 0;
my ($schema, $table);
my $properties = q{SELECT reloptions, obj_description(oid,'pg_class')
FROM pg_class WHERE oid='orders'::regclass};

$a->query_safe(q{
CREATE ROLE migration;
CREATE TABLE public.payments (id int PRIMARY KEY);
GRANT INSERT ON public.payments TO migration;
SELECT ddlsync.register_table('public.payments');
SET client_min_messages = warning;
SET TIME ZONE 'UTC'});
$b->query_safe("SET TIME ZONE 'UTC'");

sub definition
{
	my ($session) = @_;
	$session->query_safe("RESET ROLE") if $session == $a;
	my $report = $session->query_safe("\\set table $schema.$table\n\\i tools/schema.sql",
		verbose => 0);
	$session->query_safe("SET ROLE migration") if $session == $a;
	return $report;
}

sub rows
{
	my ($session) = @_;
	return $session->query_safe("SELECT row_to_json(o) FROM $table o ORDER BY id", verbose => 0);
}

# The marker commits separately. It also exercises an unrelated table and
# lets us check negative results without assuming a fixed replication delay.
sub progress
{
	++$marker;
	$a->query_safe("INSERT INTO public.payments VALUES ($marker)");
	check_payment($sub, 'grid', $marker, shift);
}

sub check_table
{
	my ($case, $dropped) = @_;
	progress($case ? "$case\@progress" : undef);
	my $expected = definition($a);
	if ($case)
	{
		my $status = $dropped ? 'missing table' : 'registered';
		like($expected, qr/"registration", "$status"/, "$case\@registration");
	}
	is(definition($b), $expected, $case ? "$case\@definition" : "definition of $table");
	if ($dropped)
	{
		is($b->query_safe(q{SELECT to_regclass('orders') IS NULL}), 't', "$case\@data table is gone");
	}
	else
	{
		is(rows($b), rows($a), $case ? "$case\@data" : 'existing rows match');
	}
}

sub write_rows
{
	my ($sql) = @_;
	$a->query_safe($sql);
	progress();
	is(rows($b), rows($a), 'new values and keys match');
}

sub rejected
{
	my ($node, $sql, $reason) = @_;
	my ($rc, undef, $err) = $node->psql('postgres',
		"SET search_path = $schema; BEGIN; $sql; ROLLBACK");
	isnt($rc, 0, 'invalid operation fails');
	like($err, $reason, 'diagnostic identifies the cause');
}

sub exercise
{
	my ($name, $stage, $spec) = @_;
	my $case = "$name.$stage";
	$schema = lc $name . "_$stage";
	$schema =~ tr/-/_/;
	$table = 'orders';
	my $columns = $spec->{columns} // 'id int PRIMARY KEY, qty int, note text';
	my $setup = $spec->{setup} // '';
	my $steps = $spec->{steps} // [[$spec->{ddl}, $spec->{probe}, $spec->{visible}]];
	my $live = $stage eq 'live' || $stage eq 'undo';

	$a->query_safe(qq{
CREATE SCHEMA $schema AUTHORIZATION migration;
SET search_path = $schema;
SET ROLE migration;
CREATE TABLE orders ($columns);
$setup});
	$b->query_safe("SET search_path = $schema");

	# Bootstrap tests define the feature first. All other cases start
	# with an already registered table.
	$a->query_safe($steps->[0][0]) if $stage eq 'new' && defined $steps->[0][0];
	$a->query_safe(q{
RESET ROLE;
SELECT ddlsync.register_table('orders');
SET ROLE migration});
	if ($live)
	{
		$a->query_safe("INSERT INTO orders (id, qty, note) VALUES (1,4,'old')");
		$a->query_safe($spec->{seed}) if $spec->{seed};
	}

	my $error = $spec->{reject} // ($live ? $spec->{reject_live} : undef);
	if ($stage eq 'undo' || $error)
	{
		my $before = definition($a);
		my $original = $a->query_safe($properties);
		my $old = rows($a);
		if ($stage eq 'undo')
		{
			$a->query_safe('BEGIN');
			for my $step (@$steps)
			{
				# Check the effect inside this transaction. The schema report
				# opens and commits its own transaction, so use owner SQL here.
				my ($ddl, undef, $visible, $repair) = @$step;
				$a->query_safe($ddl);
				is($a->query_safe($visible), 't', "visible before rollback: $ddl");
				$a->query_safe($repair) if $repair;
			}
			$a->query_safe('ROLLBACK');
		}
		else
		{
			rejected($pub, "SET ROLE migration; $spec->{ddl}", $error);
		}
		is(definition($a), $before, 'original definition preserved');
		is(rows($a), $old, 'original rows preserved');
		is($a->query_safe($properties), $original, 'comment and storage unchanged');
		check_table($case);
		is($b->query_safe($properties), $original, 'no remote side effects');
		write_rows("INSERT INTO orders (id, qty, note) VALUES (90,9,'next')");
	}
	else
	{
		for my $step (@$steps)
		{
			my ($ddl, $probe) = @$step;
			$a->query_safe($ddl) unless $stage eq 'new';
			$table = $spec->{rename} if $spec->{rename};
			check_table($step == $steps->[-1] ? $case : undef, $spec->{drop});
			$probe->($live);
		}
	}
	$a->query_safe('RESET ROLE');
}

sub migration
{
	my ($name, %spec) = @_;
	my @stages = split / /, ($spec{stages} // 'empty live undo');
	unshift @stages, 'new' if $spec{new};
	for my $stage (@stages)
	{
		subtest "$name.$stage" => sub { exercise($name, $stage, \%spec) };
	}
}

my $old_item = 'SELECT item IS NULL FROM orders WHERE id=1';
migration('COL-01', new => 1,
	ddl => 'ALTER TABLE orders ADD COLUMN item text',
	visible => $old_item,
	probe => sub {
		my ($live) = @_;
		is($b->query_safe($old_item), 't', 'old item is NULL') if $live;
		write_rows("INSERT INTO orders(id,item) VALUES (2,NULL),(3,''),(4,'abc')");
		is($b->query_safe(q{SELECT json_agg(item ORDER BY id) FROM orders WHERE id > 1}),
			'[null, "", "abc"]', 'NULL, empty text and a value stay distinct');
	});

migration('COL-02', new => 1,
	ddl => 'ALTER TABLE orders ADD COLUMN discount int NOT NULL DEFAULT 10',
	visible => 'SELECT discount=10 FROM orders WHERE id=1',
	probe => sub {
		my ($live) = @_;
		write_rows(q{
INSERT INTO orders(id) VALUES (2);
INSERT INTO orders(id,discount) VALUES (3,50)});
		is($b->query_safe('SELECT discount FROM orders ORDER BY id'),
			$live ? "10\n10\n50" : "10\n50", 'backfill, omitted and supplied discounts');
		rejected($sub, 'INSERT INTO orders(id,discount) VALUES (4,NULL)', qr/discount.*not-null/);
	});

my $timestamp = sub {
	write_rows('INSERT INTO orders(id) VALUES (2)');
	is($b->query_safe('SELECT id FROM orders WHERE created_at IS NOT NULL'),
		'2', 'only the new row receives a timestamp');
};
migration('COL-03', new => 1, stages => 'empty live',
	ddl => 'ALTER TABLE orders ADD COLUMN created_at timestamptz DEFAULT now()',
	reject_live => qr/immutable.*created_at/, probe => $timestamp);
migration('COL-04',
	steps => [
		['ALTER TABLE orders ADD COLUMN created_at timestamptz', sub {
			is($b->query_safe('SELECT count(created_at) FROM orders'), '0', 'no backfill');
		}, 'SELECT created_at IS NULL FROM orders WHERE id=1'],
		['ALTER TABLE orders ALTER COLUMN created_at SET DEFAULT now()', $timestamp,
		 'INSERT INTO orders(id) VALUES (2) RETURNING created_at=now()']]);

migration('COL-05',
	ddl => 'ALTER TABLE orders ALTER COLUMN qty TYPE bigint',
	visible => q{SELECT pg_typeof(qty)='bigint'::regtype AND qty=4 FROM orders WHERE id=1},
	probe => sub {
		write_rows('INSERT INTO orders(id,qty) VALUES (2,3000000000)');
		is($b->query_safe('SELECT qty FROM orders WHERE id=2'), '3000000000', 'wide value');
	});
migration('COL-06',
	ddl => 'ALTER TABLE orders ALTER COLUMN note TYPE text COLLATE "C"',
	visible => q{SELECT pg_collation_for(note)='"C"' FROM orders WHERE id=1},
	probe => sub {
		write_rows(q{INSERT INTO orders(id,note) VALUES (2,'b'),(3,'A')});
		is($b->query_safe(q{SELECT note FROM orders WHERE id>1 ORDER BY note}),
			"A\nb", 'ordering under C collation');
	});
migration('COL-07',
	ddl => 'ALTER TABLE orders DROP COLUMN note',
	visible => q{SELECT NOT (to_jsonb(o) ? 'note') FROM orders o WHERE id=1},
	probe => sub {
		write_rows('INSERT INTO orders VALUES (2,5); UPDATE orders SET qty=qty+1');
	});
migration('COL-08',
	ddl => 'ALTER TABLE orders RENAME COLUMN qty TO units',
	visible => 'SELECT units=4 FROM orders WHERE id=1',
	probe => sub {
		write_rows('INSERT INTO orders(id,units) VALUES (2,5)');
	});

sub default_step
{
	my ($action, $id, $expected) = @_;
	my $insert = "INSERT INTO orders(id) VALUES ($id)";
	return ["ALTER TABLE orders ALTER COLUMN qty $action", sub {
		write_rows($insert);
		is($b->query_safe("SELECT coalesce(qty::text,'NULL') FROM orders WHERE id=$id"),
			$expected, "omitted quantity for order $id");
	}, "$insert RETURNING qty IS NOT DISTINCT FROM $expected"];
}
migration('COL-09', steps => [
	default_step('SET DEFAULT 9', 2, '9'),
	default_step('SET DEFAULT 42', 3, '42'),
	default_step('DROP DEFAULT', 4, 'NULL')]);
migration('COL-10',
	setup => 'ALTER TABLE orders ALTER COLUMN qty SET DEFAULT 9',
	steps => [default_step('SET DEFAULT NULL', 2, 'NULL')]);

for my $kind (qw(STORED VIRTUAL))
{
	migration($kind eq 'STORED' ? 'GEN-01' : 'GEN-02', new => 1,
		ddl => "ALTER TABLE orders ADD COLUMN total int GENERATED ALWAYS AS (qty * 2) $kind",
		visible => 'SELECT total=8 FROM orders WHERE id=1',
		probe => sub {
			write_rows('INSERT INTO orders(id,qty) VALUES (2,4)');
			is($b->query_safe('SELECT DISTINCT total FROM orders'), '8', 'computed on insert');
			write_rows('UPDATE orders SET qty=5');
			is($b->query_safe('SELECT DISTINCT total FROM orders'), '10', 'recomputed on update');
		});
}
my $generated = 'ALTER TABLE orders ADD COLUMN total int GENERATED ALWAYS AS (qty * 2) STORED';
migration('GEN-03', setup => $generated,
	ddl => 'ALTER TABLE orders ALTER COLUMN total SET EXPRESSION AS (qty * 3)',
	visible => 'SELECT total=12 FROM orders WHERE id=1',
	probe => sub {
		write_rows('INSERT INTO orders(id,qty) VALUES (2,4)');
		is($b->query_safe('SELECT DISTINCT total FROM orders'), '12', 'replacement formula');
	});
migration('GEN-04', setup => $generated,
	ddl => 'ALTER TABLE orders ALTER COLUMN total DROP EXPRESSION',
	visible => 'UPDATE orders SET total=99 WHERE id=1 RETURNING total=99',
	probe => sub {
		write_rows('INSERT INTO orders(id,qty,total) VALUES (2,4,99)');
		is($b->query_safe('SELECT total FROM orders WHERE id=2'), '99', 'explicit total');
	});

for my $kind (qw(serial identity))
{
	my $type = $kind eq 'serial' ? 'serial'
	  : 'int GENERATED ALWAYS AS IDENTITY (START WITH 10 INCREMENT BY 5)';
	migration($kind eq 'serial' ? 'ID-01' : 'ID-02', stages => 'new',
		columns => "id $type PRIMARY KEY, qty int, note text",
		probe => sub {
			write_rows('INSERT INTO orders(qty) VALUES (3),(4)');
			is($b->query_safe('SELECT id FROM orders ORDER BY id'),
				$kind eq 'serial' ? "1\n2" : "10\n15", 'source-generated keys');
			is($b->query_safe(q{SELECT pg_get_serial_sequence('orders','id') IS NOT NULL}),
				't', 'sequence belongs to the key');
		});
}
migration('ID-03', steps => [
	['ALTER TABLE orders ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (START WITH 10)',
	 sub { write_rows('INSERT INTO orders(qty) VALUES (5)') },
	 'INSERT INTO orders(qty) VALUES (5) RETURNING id=10'],
	['ALTER TABLE orders ALTER COLUMN id SET INCREMENT BY 5', sub {
		write_rows('INSERT INTO orders(qty) VALUES (6)');
		is($b->query_safe('SELECT id FROM orders WHERE qty=6'), '15', 'new increment');
	}, 'INSERT INTO orders(qty) VALUES (6) RETURNING id=15'],
	['ALTER TABLE orders ALTER COLUMN id DROP IDENTITY',
	 sub { write_rows('INSERT INTO orders(id,qty) VALUES (16,7)') },
	 'INSERT INTO orders(id,qty) VALUES (16,7) RETURNING id=16']]);

sub constraint_state
{
	my ($name, $state) = @_;
	return "SELECT $state FROM pg_constraint WHERE conrelid='orders'::regclass AND conname='$name'";
}

migration('KEY-01', new => 1,
	ddl => 'ALTER TABLE orders ADD CONSTRAINT required NOT NULL qty',
	visible => constraint_state('required', q{contype='n'}),
	probe => sub {
		write_rows('INSERT INTO orders(id,qty) VALUES (2,9)');
		rejected($sub, 'INSERT INTO orders(id) VALUES (3)', qr/qty.*not-null/);
	});
migration('KEY-02', new => 1,
	ddl => 'ALTER TABLE orders ADD CONSTRAINT positive CHECK (qty>0)',
	visible => constraint_state('positive', q{contype='c'}),
	probe => sub {
		write_rows('INSERT INTO orders(id,qty) VALUES (2,9)');
		rejected($sub, 'INSERT INTO orders(id,qty) VALUES (3,-1)', qr/positive/);
	});
migration('KEY-03', new => 1,
	ddl => 'ALTER TABLE orders ADD CONSTRAINT distinct_note UNIQUE (note)',
	visible => constraint_state('distinct_note', q{contype='u'}),
	probe => sub {
		write_rows("INSERT INTO orders(id,note) VALUES (2,'sku'),(3,'item')");
		rejected($sub, "INSERT INTO orders(id,note) VALUES (4,'sku')", qr/distinct_note/);
	});
migration('KEY-04', new => 1, columns => 'id int, qty int, note text',
	ddl => 'ALTER TABLE orders ADD PRIMARY KEY (id)',
	visible => constraint_state('orders_pkey', q{contype='p'}),
	probe => sub {
		write_rows('INSERT INTO orders VALUES (2,5),(3,6); UPDATE orders SET qty=7 WHERE id=2; DELETE FROM orders WHERE id=3');
		is($b->query_safe('SELECT id,qty FROM orders WHERE id>1'), '2|7', 'modified the right keys');
	});

my $repair = 'UPDATE orders SET qty=1 WHERE qty<0';
migration('KEY-05', stages => 'live undo',
	seed => 'INSERT INTO orders VALUES (8,-1)',
	steps => [
		['ALTER TABLE orders ADD CONSTRAINT positive CHECK (qty>0) NOT VALID', sub {
			rejected($sub, 'INSERT INTO orders VALUES (9,-1)', qr/positive/);
			rejected($pub, 'ALTER TABLE orders VALIDATE CONSTRAINT positive', qr/positive/);
			write_rows($repair);
		}, constraint_state('positive', 'NOT convalidated'), $repair],
		['ALTER TABLE orders VALIDATE CONSTRAINT positive', sub {
			is($b->query_safe(constraint_state('positive', 'convalidated')),
				't', 'checked existing rows');
		}, constraint_state('positive', 'convalidated')]]);
migration('KEY-06', setup => 'ALTER TABLE orders ADD CONSTRAINT positive CHECK (qty>0)',
	steps => [
		['ALTER TABLE orders RENAME CONSTRAINT positive TO valid_qty',
		 sub { rejected($sub, 'INSERT INTO orders VALUES (9,-1)', qr/valid_qty/) },
		 constraint_state('valid_qty', q{contype='c'})],
		['ALTER TABLE orders DROP CONSTRAINT valid_qty',
		 sub { write_rows('INSERT INTO orders VALUES (9,-1)') },
		 'INSERT INTO orders VALUES (9,-1) RETURNING qty=-1']]);

my $indexed_rows = sub {
	write_rows("INSERT INTO orders VALUES (2,1,'one'),(3,0,'zero')");
	is($b->query_safe(q{SELECT lower(note) FROM orders WHERE id>1 AND qty>0}),
		'one', 'predicate includes only the positive quantity');
};
migration('IDX-01', new => 1, ddl => 'CREATE INDEX by_qty ON orders(qty DESC)',
	visible => q{SELECT to_regclass('by_qty') IS NOT NULL},
	probe => $indexed_rows);
migration('IDX-02', new => 1,
	ddl => 'CREATE INDEX by_note ON orders(lower(note)) WHERE qty>0',
	visible => q{SELECT to_regclass('by_note') IS NOT NULL},
	probe => $indexed_rows);
my $renamed = q{SELECT to_regclass('by_qty') IS NULL AND to_regclass('by_units') IS NOT NULL};
my $gone = q{SELECT to_regclass('by_units') IS NULL};
migration('IDX-03', setup => 'CREATE INDEX by_qty ON orders(qty)',
	steps => [
		['ALTER INDEX by_qty RENAME TO by_units', sub {
			is($b->query_safe($renamed), 't', 'only the new index name exists');
		}, $renamed],
		['DROP INDEX by_units', sub {
			is($b->query_safe($gone), 't', 'index gone');
			$indexed_rows->();
		}, $gone]]);
migration('IDX-04', new => 1,
	columns => 'id int PRIMARY KEY, qty int NOT NULL, note text',
	setup => 'CREATE UNIQUE INDEX by_qty ON orders(qty)',
	ddl => 'ALTER TABLE orders REPLICA IDENTITY USING INDEX by_qty',
	visible => q{SELECT indisreplident FROM pg_index WHERE indexrelid='by_qty'::regclass},
	probe => sub {
		write_rows('INSERT INTO orders VALUES (2,5); UPDATE orders SET qty=6 WHERE qty=5');
		is($b->query_safe('SELECT id FROM orders WHERE qty=6'), '2', 'updated identity key');
		write_rows('DELETE FROM orders WHERE qty=6');
	});

migration('OBJ-01', rename => 'vip_orders', ddl => 'ALTER TABLE orders RENAME TO vip_orders',
	visible => q{SELECT to_regclass('orders') IS NULL AND to_regclass('vip_orders') IS NOT NULL},
	probe => sub {
		is($b->query_safe(q{SELECT to_regclass('orders') IS NULL}), 't', 'old name gone');
		$a->query_safe('ALTER TABLE vip_orders ADD COLUMN price int');
		write_rows('INSERT INTO vip_orders(id,price) VALUES (2,9)');
	});
migration('OBJ-02', drop => 1, ddl => 'DROP TABLE orders',
	visible => q{SELECT to_regclass('orders') IS NULL},
	probe => sub {
		for my $session ($a,$b)
		{
			$session->query_safe('RESET ROLE');
			is($session->query_safe(q{
SELECT count(*) FROM ddlsync.managed_tables m
LEFT JOIN pg_class c ON c.oid=m.relid WHERE c.oid IS NULL}), '0', 'no stale registration');
		}
		$a->query_safe('SET ROLE migration; CREATE TABLE orders(id int)');
		like(definition($a), qr/not registered/, 'replacement is independent');
	});
migration('OBJ-03', new => 1, ddl => q{COMMENT ON TABLE orders IS 'café''s menu'},
	visible => q{SELECT obj_description('orders'::regclass,'pg_class') = 'café''s menu'},
	probe => sub {
		is($b->query_safe(q{SELECT obj_description('orders'::regclass,'pg_class')}),
			"café's menu", 'exact comment text');
		write_rows('INSERT INTO orders VALUES (2,1)');
	});

migration('LOCAL-01', ddl => 'ALTER TABLE orders SET (fillfactor=75)',
	visible => q{SELECT 'fillfactor=75'=ANY(reloptions) FROM pg_class WHERE oid='orders'::regclass},
	probe => sub {
		my $options = q{SELECT reloptions FROM pg_class WHERE oid='orders'::regclass};
		is($a->query_safe($options), '{fillfactor=75}', 'local option changed');
		is($b->query_safe($options), '', 'subscriber retains its local settings');
		$a->query_safe('ALTER TABLE orders ADD COLUMN tag text');
		write_rows("INSERT INTO orders(id,tag) VALUES(2,'new')");
	});
migration('LIMIT-01', stages => 'empty live',
	ddl => 'ALTER TABLE orders ADD COLUMN ref int GENERATED ALWAYS AS IDENTITY',
	reject => qr/adding serial or IDENTITY column/);
migration('LIMIT-02', stages => 'empty live',
	ddl => 'ALTER TABLE orders ALTER COLUMN qty TYPE bigint USING qty::bigint',
	reject => qr/TYPE .* USING is not supported/);

$a->quit;
$b->quit;
$sub->stop;
$pub->stop;
done_testing();
