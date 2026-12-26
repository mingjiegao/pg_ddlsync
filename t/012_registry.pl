# Copyright (c) 2026, PostgreSQL Global Development Group

# Single-table membership checks and transactional DROP by a table owner.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sub_registry');

# Exercise both a hit and a miss without creating thousands of relations.
$pub->safe_psql(
	'postgres', q{
CREATE ROLE migration;
CREATE ROLE other_user;
CREATE TABLE receipts (id int PRIMARY KEY);
ALTER TABLE receipts OWNER TO migration;
CREATE TABLE local_only (id int);
INSERT INTO ddlsync.managed_tables (relid)
    SELECT (1000000 + i)::oid FROM generate_series(1, 8000) AS i;
SELECT ddlsync.register_table('receipts');
ALTER TABLE local_only ADD COLUMN note text;
SET ROLE migration;
ALTER TABLE receipts ADD COLUMN customer text;
});
$pub->wait_for_catchup('sub_registry');
is($sub->safe_psql('postgres', q{
SELECT attname FROM pg_attribute WHERE attrelid = 'receipts'::regclass
  AND attname = 'customer'}), 'customer', 'REG-02.large@managed managed ALTER reaches subscriber');
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM ddlsync.ddl_channel WHERE table_name = 'local_only'}),
	'0', 'REG-02.large@unmanaged unmanaged ALTER generates no event with a large registry');
is($pub->safe_psql('postgres', q{
SELECT has_table_privilege('migration', 'ddlsync.managed_tables', 'DELETE')}),
	'f', 'owner has no registry DELETE privilege');

my ($ret, $out, $err) = $pub->psql('postgres',
	'SET ROLE other_user; DROP TABLE receipts');
isnt($ret, 0, 'an unrelated role cannot drop the registered table');
like($err, qr/must be owner/, 'PostgreSQL enforces normal ownership rules');

my $drop = 'SET ROLE migration; DROP TABLE receipts RESTRICT;';
$pub->safe_psql('postgres', "BEGIN; $drop ROLLBACK");
my $status = q{
SELECT to_regclass('receipts') IS NOT NULL,
    (SELECT count(*) FROM ddlsync.managed_tables),
    (SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type = 'drop_table')};
is($pub->safe_psql('postgres', $status), 't|8001|0',
	'REG-02.large@rollback rollback preserves the table and registration without sending a DROP');

$pub->safe_psql('postgres', 'ALTER TABLE receipts RENAME COLUMN customer TO buyer');
$pub->wait_for_catchup('sub_registry');
is($sub->safe_psql('postgres', q{
SELECT attname FROM pg_attribute WHERE attrelid = 'receipts'::regclass
  AND attname = 'buyer'}), 'buyer', 'REG-02.large@rename ALTER still works after rollback');

$pub->safe_psql('postgres', $drop);
$pub->wait_for_catchup('sub_registry');
is($pub->safe_psql('postgres', $status), 'f|8000|1',
	'REG-02.large@drop owner DROP removes a single registration and emits one event');
is($sub->safe_psql('postgres', $status), 'f|0|0',
	'REG-02.large@subscriber subscriber drops the table and removes its registration');

$sub->stop;
$pub->stop;
done_testing();
