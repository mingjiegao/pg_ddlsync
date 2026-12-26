# Copyright (c) 2026, PostgreSQL Global Development Group

# A surviving stream must not conceal a missing expected destination.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', q{
CREATE ROLE merchant;
CREATE PUBLICATION p_biz;
CREATE PUBLICATION p_local});
my $b = node('shop');
my $c = node('archive');
subscribe($pub, $b, 'shop', 'p_ddl, p_biz, p_local');
subscribe($pub, $c, 'archive');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE notes (id int PRIMARY KEY);
ALTER PUBLICATION p_biz ADD TABLE orders;
ALTER PUBLICATION p_local ADD TABLE notes;
ALTER TABLE orders OWNER TO merchant;
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('notes');
INSERT INTO orders VALUES (1)});
$pub->wait_for_catchup($_) for qw(shop archive);

my $config = 'SET pg_ddlsync.required_ddl_slots';
my $both = "$config = 'shop, archive';";
my $add = 'ALTER TABLE orders ADD COLUMN qty int DEFAULT 5';
my $events = q{SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type = 'ddl'};
sub reject
{
	my ($sql, $reason, $case) = @_;
	my ($rc, undef, $err) = $pub->psql('postgres', $sql);
	isnt($rc, 0, $case ? "$case\@rejected rejected" : "reject $sql");
	like($err, $reason, $case ? "$case\@diagnostic identifies the problem" : 'invalid list diagnostic');
}

for my $bad ('shop,shop', 'shop,', 'wrong-name', ' ', 'x' x 64)
{
	reject("$config = '$bad'", qr/invalid value for parameter/);
}
my $no_match = qr/required logical replication slot "archive" has no matching stream/;
reject("$both ALTER TABLE notes ADD COLUMN memo text", $no_match, 'ROUTE-14.unmatched');
$pub->safe_psql('postgres', "$both SET ROLE merchant; $add");
for my $n ($b, $c)
{
	$pub->wait_for_catchup($n->name);
	is($n->safe_psql('postgres', 'TABLE orders'), '1|5', 'ROUTE-14.owner@rows-' . $n->name . ' destination ready');
}

# RELEASE preserves the check even after a session setting changes.
my $session = $pub->background_psql('postgres', on_error_stop => 0);
my $rename = 'ALTER TABLE orders RENAME COLUMN qty TO amount';
my $trial = $pub->background_psql('postgres');
$trial->query_safe("BEGIN; SAVEPOINT s; $both ALTER TABLE orders ADD COLUMN discarded int; ROLLBACK TO s");
$session->query_safe("BEGIN; SAVEPOINT s; $both $rename; RELEASE s; RESET pg_ddlsync.required_ddl_slots");
$c->safe_psql('postgres', 'ALTER SUBSCRIPTION archive DISABLE');
$pub->poll_query_until('postgres',
	q{SELECT NOT active FROM pg_replication_slots WHERE slot_name='archive'})
  or die 'archive slot still active';
my ($state, $failed) = $session->query("COMMIT;\n\\echo :SQLSTATE");
$session->quit;
ok($failed, 'ROUTE-14.commit@rejected lost destination stops commit');
is($trial->query_safe("COMMIT;\n\\echo :SQLSTATE"), '00000',
	'ROUTE-14.rollback@commit a reverted change no longer requires its former destination');
$trial->quit;
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_attribute WHERE attrelid = 'orders'::regclass AND attname = 'discarded'}),
	'0', 'ROUTE-14.rollback@column savepoint rollback discards the column before commit');
is($state, '55000', 'ROUTE-14.commit@state slot must still be ready at commit');
is($pub->safe_psql('postgres', 'SELECT qty FROM orders'), '5', 'ROUTE-14.commit@unchanged rename rolled back');
reject("$both $rename", qr/slot "archive" is not ready/, 'ROUTE-14.inactive');
$pub->safe_psql('postgres', q{SELECT pg_drop_replication_slot('archive')});
reject("$both $rename", $no_match, 'ROUTE-14.missing');
is($pub->safe_psql('postgres', $events), '1', 'ROUTE-14.rollback@events no channel rows for aborted changes');

# A savepoint rollback must discard its own requirement but retain outer work.
$pub->safe_psql('postgres', q{SELECT pg_create_logical_replication_slot('offline', 'pgoutput')});
$pub->safe_psql('postgres', qq{
BEGIN;
$config = 'shop';
$rename;
SAVEPOINT trial;
ALTER TABLE notes ADD COLUMN discarded int;
ROLLBACK TO trial;
COMMIT});
$pub->wait_for_catchup('shop');
is($b->safe_psql('postgres', 'SELECT amount FROM orders'), '5',
	'ROUTE-14.scoped@rows unrelated inactive slot does not block an explicit route');
is($pub->safe_psql('postgres', $events), '2', 'ROUTE-14.scoped@events only the outer event committed');
$c->stop;
$b->stop;
$pub->stop;
done_testing();
