# Copyright (c) 2026, PostgreSQL Global Development Group

# Retry an unsuccessful migration after correcting the offending rows.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'retry', undef, 'WITH (disable_on_error = true)');
sub publish { $pub->safe_psql('postgres', shift); }
publish(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});

my $marker = 0;
sub progress
{
	++$marker;
	publish("INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'retry', $marker);
}

sub rejected
{
	my ($node, $sql, $state, $label) = @_;
	my ($rc, undef, $err) = $node->psql('postgres', "\\set VERBOSITY verbose\nBEGIN; $sql; ROLLBACK;");
	isnt($rc, 0, "rejected on " . $node->name);
	like($err, qr/ERROR:\s+$state:/, "$label expected SQLSTATE $state");
}

sub report
{
	return "\\set table public.$_[0]\n\\i tools/schema.sql";
}

sub verify
{
	my ($table, $query, $expected, $label) = @_;
	progress();
	my $report = report($table);
	is($sub->safe_psql('postgres', $report), $pub->safe_psql('postgres', $report),
		"$label-definition definitions agree");
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', $query), $expected,
			"$label-" . $node->name . " expected keys and values");
	}
}

# The same offending value must also be refused on a fresh insert after
# the repair. The second row (10) stays untouched throughout the migration.
for my $spec (
	['varchar', 'varchar(20)', "'too long'", 'ALTER COLUMN v TYPE varchar(4)', '22001'],
	['numeric', 'numeric(7,2)', '1234.56', 'ALTER COLUMN v TYPE numeric(5,2)', '22003'],
	['not-null', 'int', 'NULL', 'ALTER COLUMN v SET NOT NULL', '23502'],
	['unique', 'int', '10', 'ADD UNIQUE(v)', '23505'],
	['check', 'int', '-1', 'ADD CHECK(v > 0)', '23514'])
{
	my ($key, $type, $bad, $action, $state) = @$spec;
	my $case = "RETRY-01.$key";
	my $table = "orders_$key";
	$table =~ tr/-/_/;
	publish(qq{
CREATE TABLE $table(id int PRIMARY KEY, v $type);
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,$bad),(2,'10')});
	$pub->wait_for_catchup('retry');
	my $report = report($table);
	my $rows = "SELECT id, coalesce(v::text, '<NULL>') FROM $table ORDER BY id";
	my $before = $pub->safe_psql('postgres', "$report\n$rows");
	my $alter = "ALTER TABLE $table $action";
	rejected($pub, $alter, $state, "$case\@alter");
	progress();
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', "$report\n$rows"), $before,
			"$case\@unchanged-" . $node->name . " definition and rows preserved");
	}

	publish(qq{
UPDATE $table SET v='20' WHERE id=1;
$alter;
INSERT INTO $table VALUES (3,'30')});
	my $scale = $key eq 'numeric' ? '.00' : '';
	verify($table, $rows, "1|20$scale\n2|10$scale\n3|30$scale", "$case\@retry");
	for my $node ($pub, $sub)
	{
		rejected($node, "INSERT INTO $table VALUES (4,$bad)", $state, "$case\@write-" . $node->name);
	}
}

# Distinguish a row by the replacement key when the former key is shared.
publish(q{
CREATE TABLE parcels(id int PRIMARY KEY, region text NOT NULL);
SELECT ddlsync.register_table('parcels');
INSERT INTO parcels VALUES (1,'east');
ALTER TABLE parcels DROP CONSTRAINT parcels_pkey, ADD PRIMARY KEY (region,id);
INSERT INTO parcels VALUES (1,'west');
UPDATE parcels SET region='north' WHERE id=1 AND region='east'});
my $parcels = 'SELECT * FROM parcels ORDER BY region';
verify('parcels', $parcels, "1|north\n1|west", 'RETRY-02.composite@update');
for my $node ($pub, $sub)
{
	is($node->safe_psql('postgres', q{
SELECT pg_get_constraintdef(oid) FROM pg_constraint
WHERE conrelid='parcels'::regclass AND contype='p'}), 'PRIMARY KEY (region, id)',
		'RETRY-02.composite@key-' . $node->name . ' ordered key');
}
publish("DELETE FROM parcels WHERE id=1 AND region='north'");
verify('parcels', $parcels, '1|west', 'RETRY-02.composite@delete');

publish(q{
CREATE TABLE codes(id int PRIMARY KEY, code int);
SELECT ddlsync.register_table('codes');
INSERT INTO codes VALUES (1,NULL);
ALTER TABLE codes ADD UNIQUE NULLS NOT DISTINCT (code)});
$pub->wait_for_catchup('retry');
for my $node ($pub, $sub)
{
	rejected($node, 'INSERT INTO codes VALUES (2,NULL)', '23505',
		'RETRY-03.nulls-not-distinct@reject-' . $node->name);
}
publish('UPDATE codes SET code=1 WHERE id=1; INSERT INTO codes VALUES (2,NULL)');
verify('codes', 'SELECT id, code, code IS NULL FROM codes ORDER BY id',
	"1|1|f\n2||t", 'RETRY-03.nulls-not-distinct@retry');

my $migration = q{ALTER TABLE carts DROP COLUMN IF EXISTS note,
    ADD COLUMN IF NOT EXISTS qty int DEFAULT 4};
publish(qq{
CREATE TABLE carts(id int PRIMARY KEY, note text);
SELECT ddlsync.register_table('carts');
INSERT INTO carts VALUES (1,'old'), (2,'old');
$migration});
my $carts = 'SELECT * FROM carts ORDER BY id';
verify('carts', $carts, "1|4\n2|4", 'RETRY-04.repeat@backfill');
publish(qq{
UPDATE carts SET qty=7 WHERE id=1;
$migration;
INSERT INTO carts(id) VALUES (3)});
verify('carts', $carts, "1|7\n2|4\n3|4", 'RETRY-04.repeat@rerun');

$sub->stop;
$pub->stop;
done_testing();
