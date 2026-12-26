# Copyright (c) 2026, PostgreSQL Global Development Group

# Hold the binary copy on an uncommitted key while new writes reach WAL.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_ready);

my $schema = q{
CREATE TABLE lookup(id int PRIMARY KEY);
CREATE TABLE native_refs(id int PRIMARY KEY, ref regclass);
CREATE TABLE managed_refs(id int PRIMARY KEY, ref regclass, refs regclass[]);
CREATE TYPE phase AS ENUM ('open', 'paid');
CREATE TABLE orders (id int PRIMARY KEY, state phase, items int[], metadata jsonb, raw bytea);
};
my $a = node('a', $schema . 'CREATE PUBLICATION p_biz FOR TABLE native_refs, managed_refs');
my $b = node('b', 'CREATE TABLE local_only(id int);' . $schema);
my $oid = q{SELECT 'public.lookup'::regclass::oid};
isnt($a->safe_psql('postgres', $oid), $b->safe_psql('postgres', $oid),
	'ROUTE-16.binary@oid lookup has different local OIDs');
subscribe($a, $b, 'ab', undef, 'WITH (binary = true)');
$a->safe_psql('postgres', q{
INSERT INTO orders VALUES (1, 'open', '[0:1]={4,8}', '{"old":true}', '\x00ff');
ALTER PUBLICATION p_biz ADD TABLE orders;
});

my $gate = $b->background_psql('postgres');
$gate->query_safe('BEGIN; INSERT INTO orders (id) VALUES (1)');
my $pid = $gate->query_safe('SELECT pg_backend_pid()');
$b->safe_psql('postgres', 'ALTER SUBSCRIPTION ab REFRESH PUBLICATION');
$b->poll_query_until('postgres', qq{
SELECT EXISTS (SELECT FROM pg_stat_subscription
 WHERE relid = 'orders'::regclass AND $pid = ANY(pg_blocking_pids(pid)))})
  or die 'initial copy did not reach the uncommitted key';

$a->safe_psql('postgres', q{
UPDATE orders SET state = 'paid' WHERE id = 1;
INSERT INTO orders VALUES (2, 'open', '{1,2}', '{"new":1}', '\x0041');
});
my $register = q{SELECT ddlsync.register_table('orders')};
my ($rc, $out, $err) = $a->psql('postgres', "SET lock_timeout = '250ms'; $register");
isnt($rc, 0, 'JOIN-12.during-copy@rejected registration cannot overtake COPY');
like($err, qr/lock timeout/, 'JOIN-12.during-copy@lock COPY still holds the source table lock');
my $registered = q{SELECT count(*) FROM ddlsync.managed_tables WHERE relid = 'orders'::regclass};
is($_->safe_psql('postgres', $registered), '0', 'JOIN-12.during-copy@registry-' . $_->name . ' no premature registration') for ($a, $b);

$gate->query_safe('ROLLBACK');
$gate->quit;
wait_ready($a, $b, 'ab');
my $rows = 'SELECT * FROM orders ORDER BY id';
is($b->safe_psql('postgres', $rows), $a->safe_psql('postgres', $rows),
	'JOIN-12.after-copy@rows initial row, concurrent update and new row match');

my $binary = q{SELECT a.query LIKE '%binary%' FROM pg_stat_activity a
JOIN pg_stat_replication r USING (pid)
WHERE r.application_name='ab' AND r.state='streaming' AND a.query LIKE 'START_REPLICATION%'};
is($a->safe_psql('postgres', $binary), 't', 'ROUTE-13.binary@sender sender streams in binary mode');
$a->safe_psql('postgres', qq{
$register;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders VALUES (3, 'paid', '[2:3]={7,9}', '{"v":2}', '\\x00ff', 5);
});
$a->wait_for_catchup('ab');
is($_->safe_psql('postgres', $registered), '1', 'JOIN-12.after-copy@registry-' . $_->name . ' registered once') for ($a, $b);
is($b->safe_psql('postgres', $rows), $a->safe_psql('postgres', $rows),
	'ROUTE-13.binary@rows history, typed values and post-migration insert match');

# regclasssend transmits an OID, while text input resolves a local name.
my $status = '\i tools/status.sql';
my $warning = $b->safe_psql('postgres', $status);
like($warning, qr/public\.native_refs\|ref\|binary regclass/, 'ROUTE-16.binary@native warn before registering a native table');
$a->safe_psql('postgres', q{
SELECT ddlsync.register_table('managed_refs');
INSERT INTO native_refs VALUES (1, 'public.lookup');
INSERT INTO managed_refs VALUES (1, 'public.lookup', ARRAY['public.lookup'::regclass])});
$a->wait_for_catchup('ab');
like($b->safe_psql('postgres', $status), qr/public\.managed_refs\|refs\|binary regclass/,
	'ROUTE-16.binary@managed status identifies a mapped regclass array');
my $refs = q{
SELECT id, ref = 'public.lookup'::regclass FROM native_refs ORDER BY id;
SELECT id, ref = 'public.lookup'::regclass, refs[1] = 'public.lookup'::regclass
FROM managed_refs ORDER BY id};
is($a->safe_psql('postgres', $refs), "1|t\n1|t|t", 'ROUTE-16.binary@publisher references name lookup on the publisher');
is($b->safe_psql('postgres', $refs), "1|f\n1|f|f", 'ROUTE-16.binary@subscriber native and managed rows received foreign OIDs');

$b->safe_psql('postgres', 'ALTER SUBSCRIPTION ab SET (binary = false)');
ok($a->poll_query_until('postgres', $binary, 'f'), 'ROUTE-13.text@sender sender switches to text')
  or die 'sender did not switch to text';
$a->safe_psql('postgres', q{
BEGIN;
INSERT INTO native_refs VALUES (2, 'public.lookup');
INSERT INTO managed_refs VALUES (2, 'public.lookup', ARRAY['public.lookup'::regclass]);
ALTER TABLE orders RENAME qty TO units;
UPDATE orders SET units = 12, raw = '\x0080' WHERE id = 2;
INSERT INTO orders VALUES (4, 'open', '{42}', '{"v":3}', '\x61ff', 4);
COMMIT;
});
$a->wait_for_catchup('ab');
my $values = 'SELECT id, state, items, metadata, raw, units FROM orders ORDER BY id';
is($b->safe_psql('postgres', $values), $a->safe_psql('postgres', $values),
	'ROUTE-13.text@rows rename, update and new row match after switching modes');

unlike($b->safe_psql('postgres', $status), qr/binary regclass/, 'ROUTE-16.text@status no binary warning in text mode');
is($b->safe_psql('postgres', $refs), "1|f\n2|t\n1|f|f\n2|t|t",
	'ROUTE-16.text@rows text resolves local names without repairing prior rows');

$b->stop;
$a->stop;
done_testing();
