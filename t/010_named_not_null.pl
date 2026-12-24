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
check_change('drop a named NOT NULL constraint before inserting a NULL', q{
ALTER TABLE orders DROP CONSTRAINT "SKU required";
INSERT INTO orders (amount, qty) VALUES (12, NULL);
});
check_change('a NOT VALID constraint permits existing NULLs', q{
ALTER TABLE orders ADD CONSTRAINT "Qty required" NOT NULL qty NOT VALID;
});
check_change('rewrite generated values before enforcing a new NOT NULL', q{
ALTER TABLE orders ALTER COLUMN calc SET EXPRESSION AS (coalesce(qty, 0) * 12),
    ADD CONSTRAINT calc_nn NOT NULL calc;
});
check_change('explicit validation and ALTER COLUMN SET NOT NULL both validate', q{
UPDATE orders SET qty = 3;
ALTER TABLE orders VALIDATE CONSTRAINT "Qty required";
ALTER TABLE orders ALTER COLUMN amount SET NOT NULL;
});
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
