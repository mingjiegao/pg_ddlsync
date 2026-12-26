# Copyright (c) 2026, PostgreSQL Global Development Group

# A failed migration on the relay must also undo its local sequence reset.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $publication = 'CREATE PUBLICATION p_biz FOR ALL TABLES';
my $type = 'CREATE DOMAIN stage AS smallint';
my $a = node('a', "$publication; $type");
my $b = node('b', $publication);
my $c = node('c', $type);
subscribe($b, $c, 'bc');
subscribe($a, $b, 'ab', undef, 'WITH (disable_on_error = true)');

$a->safe_psql('postgres', q{
CREATE TABLE bills(id bigint GENERATED ALWAYS AS IDENTITY (START WITH 5000000000) PRIMARY KEY);
SELECT ddlsync.register_table('bills');
ALTER TABLE bills ALTER id SET START WITH 10 RESTART WITH 25;
INSERT INTO bills DEFAULT VALUES});
$a->wait_for_catchup('ab');
$b->wait_for_catchup('bc');
$c->safe_psql('postgres', q{SELECT setval('bills_id_seq', 88)});

my $state = q{
SELECT seqtypid::regtype, last_value, is_called FROM pg_sequence, bills_id_seq
WHERE seqrelid = pg_get_serial_sequence('bills', 'id')::regclass;
TABLE bills ORDER BY id};
my $events = 'SELECT op_type, ddl_sql FROM ddlsync.ddl_channel ORDER BY 1, 2';
my $before = $b->safe_psql('postgres', $events);
my $offset = -s $b->logfile;
$a->safe_psql('postgres', q{
BEGIN;
SAVEPOINT trial;
ALTER TABLE bills ALTER id DROP IDENTITY;
ROLLBACK TO trial;
ALTER TABLE bills ALTER id TYPE integer;
INSERT INTO bills DEFAULT VALUES;
ALTER TABLE bills ADD COLUMN status stage DEFAULT 7;
COMMIT;
INSERT INTO bills DEFAULT VALUES});
$b->wait_for_log(qr/type "public\.stage" does not exist/, $offset);
$b->poll_query_until('postgres', "SELECT NOT subenabled FROM pg_subscription WHERE subname='ab'")
  or die 'relay still enabled after missing domain';
is($b->safe_psql('postgres', $state), "bigint|5000000000|f\n25",
	'TX-13.rollback@counter restores sequence type, counter and old row');
is($b->safe_psql('postgres', $events), $before, 'TX-13.rollback@events relay forwarded no partial migration');
is($c->safe_psql('postgres', $state), "bigint|88|t\n25", 'TX-13.rollback@downstream last hop retains its independent counter');

$b->safe_psql('postgres', $type);
$b->safe_psql('postgres', 'ALTER SUBSCRIPTION ab ENABLE');
$a->wait_for_catchup('ab');
$b->wait_for_catchup('bc');
my $rows = "25|7\n26|7\n27|7";
is($b->safe_psql('postgres', $state), "integer|10|f\n$rows",
	'TX-13.retry@counter resets only the invalid counter and applies each write once');
is($c->safe_psql('postgres', $state), "integer|88|t\n$rows",
	'TX-13.cascade@counter preserves the downstream counter through replay');
for my $node ($a, $b)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', 'SELECT DISTINCT protocol_version FROM ddlsync.ddl_channel'),
		'2', "TX-13.protocol\@version-$name current DDL format on $name");
}
my $committed = $a->safe_psql('postgres', $events);
unlike($committed, qr/DROP IDENTITY|RESTART/, 'TX-13.protocol@omitted neither the savepoint drop nor local restart was published');
is($b->safe_psql('postgres', $events), $committed, 'TX-13.protocol@events relay forwarded exactly the committed definitions');
$_->stop for ($c, $b, $a);
done_testing();
