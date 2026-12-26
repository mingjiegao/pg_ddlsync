# Copyright (c) 2026, PostgreSQL Global Development Group

# Named NOT NULL constraints carry their own validation state since PG18.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 's');

my $state = q{
SELECT a.attname, a.attnotnull, c.conname, c.convalidated,
       pg_get_constraintdef(c.oid), obj_description(c.oid, 'pg_constraint')
  FROM pg_attribute a LEFT JOIN pg_constraint c
    ON c.conrelid = a.attrelid AND c.contype = 'n' AND a.attnum = c.conkey[1]
 WHERE a.attrelid = 'orders'::regclass AND a.attnum > 0 AND NOT a.attisdropped
 ORDER BY a.attname};

sub check_change
{
	my ($msg, $sql) = @_;
	$pub->safe_psql('postgres', $sql);
	$pub->wait_for_catchup('s');
	is($sub->safe_psql('postgres', $state), $pub->safe_psql('postgres', $state), $msg);
}

# Isolate trial writes from the migrations and leave both data sets intact.
sub try_null
{
	my ($column, $allowed, $label) = @_;
	for my $node ($pub, $sub)
	{
		my $check = $label . $node->name;
		my ($ret, $out, $err) = $node->psql('postgres',
			"BEGIN; UPDATE orders SET $column = NULL WHERE id = 1 RETURNING id; ROLLBACK;");
		if ($allowed)
		{
			is($out, '1', "$check permits NULL in $column");
		}
		else
		{
			like($err, qr/null value in column "$column"/, "$check rejects NULL in $column");
		}
	}
}

check_change('bootstrap preserves names, comments and NOT VALID', q{
CREATE TABLE orders (
    id serial CONSTRAINT id_nn NOT NULL PRIMARY KEY,
    seq int GENERATED ALWAYS AS IDENTITY CONSTRAINT seq_nn NOT NULL,
    sku text CONSTRAINT "SKU required" NOT NULL NO INHERIT,
    amount int,
    ref serial,
    qty int,
    calc int GENERATED ALWAYS AS (qty * 10) STORED);
ALTER TABLE orders ALTER COLUMN ref DROP NOT NULL;
ALTER TABLE orders ADD CONSTRAINT ref_nn NOT NULL ref NOT VALID;
COMMENT ON CONSTRAINT "SKU required" ON orders IS 'Required';
ALTER TABLE orders ADD CONSTRAINT amount_nn NOT NULL amount NOT VALID;
SELECT ddlsync.register_table('orders');
});
check_change('MIX-05.drop-named-not-null@catalog drops the named constraint before inserting a NULL', q{
ALTER TABLE orders DROP CONSTRAINT "SKU required";
INSERT INTO orders (amount, qty) VALUES (12, NULL);
});
is($sub->safe_psql('postgres', 'SELECT sku IS NULL FROM orders WHERE id = 1'), 't',
	'MIX-05.drop-named-not-null@row NULL reaches the subscriber after the drop');
check_change('a NOT VALID constraint permits existing NULLs', q{
ALTER TABLE orders ADD CONSTRAINT "Qty required" NOT NULL qty NOT VALID;
});
my $validation = q{SELECT convalidated, qty FROM pg_constraint, orders
WHERE conrelid = 'orders'::regclass AND conname = 'Qty required' AND id = 1};
is($sub->safe_psql('postgres', $validation), 'f|',
	'MIX-05.validate-named-not-null@unvalidated NOT VALID keeps the existing NULL on the subscriber');
try_null('qty', 0, 'MIX-05.validate-named-not-null@before-');
check_change('rewrite generated values before enforcing a new NOT NULL', q{
ALTER TABLE orders ALTER COLUMN calc SET EXPRESSION AS (coalesce(qty, 0) * 12),
    ADD CONSTRAINT calc_nn NOT NULL calc;
});
check_change('MIX-05.validate-named-not-null@catalog explicit validation and ALTER COLUMN SET NOT NULL both validate', q{
UPDATE orders SET qty = 3;
ALTER TABLE orders VALIDATE CONSTRAINT "Qty required";
ALTER TABLE orders ALTER COLUMN amount SET NOT NULL;
});
is($sub->safe_psql('postgres', $validation), 't|3',
	'MIX-05.validate-named-not-null@row repairs the old row before validation');
try_null('qty', 0, 'MIX-05.validate-named-not-null@');
check_change('MIX-05.drop-not-null@catalog drop nullability by column', 'ALTER TABLE orders ALTER COLUMN qty DROP NOT NULL');
try_null('qty', 1, 'MIX-05.drop-not-null@');
check_change('MIX-05.set-not-null@catalog restore nullability by column', 'ALTER TABLE orders ALTER COLUMN qty SET NOT NULL');
try_null('qty', 0, 'MIX-05.set-not-null@');
check_change('automatic constraint rebuilds do not duplicate NOT NULL', q{
ALTER TABLE orders ALTER COLUMN calc SET EXPRESSION AS (coalesce(qty, 0) * 13);
ALTER TABLE orders ALTER COLUMN amount TYPE bigint;
});
check_change('same-name replacements during expression and type changes', q{
ALTER TABLE orders DROP CONSTRAINT calc_nn,
    ALTER COLUMN calc SET EXPRESSION AS (coalesce(qty, 0) * 14),
    ADD CONSTRAINT calc_nn NOT NULL calc NOT VALID;
ALTER TABLE orders DROP CONSTRAINT amount_nn,
    ALTER COLUMN amount TYPE numeric,
    ADD CONSTRAINT amount_nn NOT NULL amount NOT VALID;
});
check_change('ADD COLUMN and explicit ADD CONSTRAINT preserve names', q{
ALTER TABLE orders ADD COLUMN flag int DEFAULT 1 CONSTRAINT flag_nn NOT NULL;
ALTER TABLE orders ADD CONSTRAINT sku_nn NOT NULL sku NOT VALID;
});
check_change('same-name replacement after a column-level drop', q{
ALTER TABLE orders ALTER COLUMN qty DROP NOT NULL,
    ADD CONSTRAINT "Qty required" NOT NULL qty NOT VALID;
});
check_change('dropping by name or by column clears the correct constraint', q{
ALTER TABLE orders DROP CONSTRAINT "Qty required", ALTER COLUMN flag DROP NOT NULL;
INSERT INTO orders (sku, amount, qty, flag) VALUES ('x', 10, NULL, NULL);
});
is($sub->safe_psql('postgres', 'SELECT id, sku, amount, qty, flag, calc FROM orders ORDER BY id'),
	"1||12|3|1|42\n2|x|10|||0", 'rows reflect the changes in nullability');

$sub->stop;
$pub->stop;
done_testing();
