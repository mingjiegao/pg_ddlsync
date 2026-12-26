# Copyright (c) 2026, PostgreSQL Global Development Group

# USING INDEX must preserve the existing index on each subscriber.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sub_attach');

$pub->safe_psql('postgres', q{
CREATE ROLE migration;
CREATE ROLE other_user;
CREATE SCHEMA store AUTHORIZATION migration;
GRANT USAGE ON SCHEMA store TO other_user;
SET ROLE migration;
CREATE TABLE store.items (id int, code text, label text, tag text);
RESET ROLE;
SELECT ddlsync.register_table('store.items');
SET ROLE migration;
CREATE UNIQUE INDEX code_uq ON store.items (code);
CREATE UNIQUE INDEX "old key" ON store.items (id);
CREATE UNIQUE INDEX lbl ON store.items (label);
COMMENT ON INDEX store."old key" IS 'preserve this index';
INSERT INTO store.items VALUES (1, 'A', 'blue', 'tag1');
});
$pub->wait_for_catchup('sub_attach');

my $attach = 'ALTER TABLE store.items ADD CONSTRAINT code_uq UNIQUE USING INDEX code_uq';
my $events = q{SELECT count(*) FROM ddlsync.ddl_channel WHERE ddl_sql LIKE '%USING INDEX%'};
my ($ret, $out, $err) = $pub->psql('postgres', "SET ROLE other_user; $attach");
isnt($ret, 0, 'a non-owner cannot attach an index');
like($err, qr/must be owner/, 'PostgreSQL checks table ownership');
$pub->safe_psql('postgres', "SET ROLE migration; BEGIN; $attach; ROLLBACK");
is($pub->safe_psql('postgres', $events), '0', 'failed and rolled-back attachments emit nothing');

my $index_oids = q{SELECT indexrelid FROM pg_index WHERE indrelid = 'store.items'::regclass
    ORDER BY indexrelid};
my $before = $sub->safe_psql('postgres', $index_oids);
$pub->safe_psql('postgres', qq{
SET ROLE migration;
$attach;
ALTER TABLE store.items ADD CONSTRAINT "New Key" PRIMARY KEY USING INDEX "old key",
    ADD UNIQUE USING INDEX lbl;
INSERT INTO store.items VALUES (2, 'B', 'red', 'tag2');
});
is($pub->safe_psql('postgres', $events), '3', 'each attachment emits one USING INDEX')
  or BAIL_OUT('the subscriber cannot replay a second CREATE for the same index');
$pub->wait_for_catchup('sub_attach');
is($sub->safe_psql('postgres', $index_oids), $before,
	'MIX-04.unique@oids all three existing subscriber indexes retain their OIDs');
is($sub->safe_psql('postgres', q{SELECT obj_description('store."New Key"'::regclass)}),
	'preserve this index', 'MIX-04.primary-key@comment renamed primary index keeps its comment');
is($sub->safe_psql('postgres', q{
SELECT conname, conindid::regclass, pg_get_constraintdef(oid)
FROM pg_constraint WHERE conrelid = 'store.items'::regclass AND contype = 'p'}),
	'New Key|store."New Key"|PRIMARY KEY (id)',
	'MIX-04.primary-key@key preserves the intended column and renames the index');
is($sub->safe_psql('postgres', q{
SELECT conname, conindid::regclass, pg_get_constraintdef(oid)
FROM pg_constraint WHERE conrelid = 'store.items'::regclass AND contype = 'u'
ORDER BY conname}), "code_uq|store.code_uq|UNIQUE (code)\nlbl|store.lbl|UNIQUE (label)",
	'MIX-04.unique@key keeps both attached names and key columns');
my $schema = '\i tools/schema.sql';
is($sub->safe_psql('postgres', $schema), $pub->safe_psql('postgres', $schema),
	'named, unnamed and renamed constraints match including primary key nullability');

$pub->safe_psql('postgres', q{
SET ROLE migration;
ALTER TABLE store.items DROP CONSTRAINT code_uq,
    DROP CONSTRAINT "New Key", DROP CONSTRAINT lbl;

-- In catalog name order this would try to rename tag_idx to code_idx first.
CREATE UNIQUE INDEX code_idx ON store.items (code);
CREATE UNIQUE INDEX tag_idx ON store.items (tag);
ALTER TABLE store.items ADD CONSTRAINT renamed UNIQUE USING INDEX code_idx,
    ADD CONSTRAINT code_idx UNIQUE USING INDEX tag_idx;
});
$pub->wait_for_catchup('sub_attach');
is($sub->safe_psql('postgres', $schema), $pub->safe_psql('postgres', $schema),
	'MIX-04.unique@reuse multiple attachments can reuse an index name in command order');

$pub->safe_psql('postgres', q{
SET ROLE migration;
ALTER TABLE store.items DROP CONSTRAINT renamed, DROP CONSTRAINT code_idx;
INSERT INTO store.items VALUES (1, 'A', 'blue', 'tag3');
});
$pub->wait_for_catchup('sub_attach');
is($sub->safe_psql('postgres', $index_oids), '', 'MIX-04.unique@drop dropping constraints leaves no stale index');
is($sub->safe_psql('postgres', q{SELECT tag FROM store.items ORDER BY tag}),
	"tag1\ntag2\ntag3", 'both original and duplicate values arrived after cleanup');

$sub->stop;
$pub->stop;
done_testing();
