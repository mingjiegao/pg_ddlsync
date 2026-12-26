# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 's');

my $constraints = q{
SELECT conname, convalidated, pg_get_constraintdef(oid)
FROM pg_constraint WHERE conrelid = 'stock'::regclass ORDER BY conname};
sub migrate
{
	my ($sql, $label) = @_;
	$pub->safe_psql('postgres', $sql);
	$pub->wait_for_catchup('s');
	is($sub->safe_psql('postgres', $constraints),
		$pub->safe_psql('postgres', $constraints), $label);
}

migrate(q{
CREATE TABLE stock (
    id int PRIMARY KEY, qty int, cost int, note text,
    CONSTRAINT positive CHECK (qty > 0 AND cost >= 0),
    CONSTRAINT one_per_qty UNIQUE (qty),
    CONSTRAINT note_idx UNIQUE (note) INCLUDE (qty),
    CONSTRAINT keep CHECK (cost < 100));
SELECT ddlsync.register_table('stock');
INSERT INTO stock VALUES (1, 2, 8, 'first');
}, 'initial constraints match');

my $replace = q{
ALTER TABLE stock DROP COLUMN qty,
    ADD CONSTRAINT positive CHECK (cost > 0) NOT VALID,
    ADD CONSTRAINT one_per_qty UNIQUE (cost),
    ADD CONSTRAINT note_idx UNIQUE (note);
};
migrate("BEGIN; $replace ROLLBACK;", 'rollback keeps the original definitions');
migrate($replace, 'replace constraints on a dropped key, check expression and included column')
  or BAIL_OUT('cannot validate a missing constraint');
migrate(q{
ALTER TABLE stock VALIDATE CONSTRAINT positive;
ALTER TABLE stock ALTER cost TYPE bigint;
INSERT INTO stock VALUES (2, 42, 'second');
}, 'validation and automatic constraint rebuilds do not duplicate the replacements');
is($sub->safe_psql('postgres', 'SELECT * FROM stock ORDER BY id'),
	"1|8|first\n2|42|second", 'old and new rows match after replacing the constraints');

for my $node ($pub, $sub)
{
	my ($ret, $out, $err) = $node->psql('postgres',
		"INSERT INTO stock VALUES (3, -1, 'third')");
	like($err, qr/violates check constraint "positive"/,
		'MIX-03.check@' . $node->name . ' replacement constrains cost');
	($ret, $out, $err) = $node->psql('postgres',
		"INSERT INTO stock VALUES (3, 42, 'third')");
	like($err, qr/violates unique constraint "one_per_qty"/,
		'MIX-03.unique@' . $node->name . ' detects a duplicate cost');
}

$sub->stop;
$pub->stop;
done_testing();
