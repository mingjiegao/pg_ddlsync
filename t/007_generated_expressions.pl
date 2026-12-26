# Copyright (c) 2026, PostgreSQL Global Development Group

# Registration must validate formulas before enrolling an existing table.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $pub = PostgreSQL::Test::Cluster->new('pub');
my $sub = PostgreSQL::Test::Cluster->new('sub');
for my $node ($pub, $sub)
{
	$node->init(allows_streaming => 'logical');
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_ddlsync'");
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
}

# Identical expressions can reference different local function OIDs.
$sub->safe_psql('postgres', 'CREATE TABLE local_only (id int)');
for my $node ($pub, $sub)
{
	$node->safe_psql(
		'postgres', q{
CREATE FUNCTION public.bump(int) RETURNS int LANGUAGE sql IMMUTABLE RETURN $1 + 1;
CREATE TABLE invoice (
    id int PRIMARY KEY,
    qty int,
    bumped int GENERATED ALWAYS AS (public.bump(qty)) STORED,
    placed timestamptz,
    early boolean GENERATED ALWAYS AS
        (placed < TIMESTAMPTZ '2025-02-01 12:00:00+00') STORED,
    marker bytea GENERATED ALWAYS AS ('\x01ff'::bytea) STORED,
    total int GENERATED ALWAYS AS (qty * 100) STORED,
    label text GENERATED ALWAYS AS (CASE WHEN qty > 0 THEN 'x:;' ELSE 'y' END) VIRTUAL
);
});
}
my $fn_oid = q{SELECT 'public.bump(int)'::regprocedure::oid};
isnt($sub->safe_psql('postgres', $fn_oid), $pub->safe_psql('postgres', $fn_oid),
	'JOIN-14.formula@oids the matching generated expression uses different function OIDs');

$pub->safe_psql('postgres', 'CREATE PUBLICATION p_biz FOR TABLE invoice');
$sub->safe_psql(
	'postgres', q{
ALTER TABLE invoice ALTER COLUMN total SET EXPRESSION AS (qty * 90);
CREATE PUBLICATION p_down FOR TABLE invoice;
});
my $connstr = $pub->connstr . ' dbname=postgres';
$sub->safe_psql('postgres', qq{
CREATE SUBSCRIPTION sub_invoice CONNECTION '$connstr' PUBLICATION p_ddl, p_biz
    WITH (copy_data = false, disable_on_error = true);
});
$sub->wait_for_subscription_sync($pub, 'sub_invoice');

my $offset = -s $sub->logfile;
$pub->safe_psql(
	'postgres', q{
SET TimeZone = 'Asia/Shanghai';
SET bytea_output = 'escape';
SELECT ddlsync.register_table('invoice');
ALTER TABLE invoice ADD COLUMN note text DEFAULT 'queued';
INSERT INTO invoice (id, qty, placed) VALUES (1, 3, '2025-01-01 12:00:00+00');
});

# Wait for either outcome so that a missed check fails promptly.
my $disabled =
  q{SELECT NOT subenabled FROM pg_subscription WHERE subname = 'sub_invoice'};
$sub->poll_query_until('postgres',
	"SELECT ($disabled) OR EXISTS (SELECT FROM ddlsync.managed_tables)")
  or die 'registration did not reach the subscriber';
my $stopped = $sub->safe_psql('postgres', $disabled);
is($stopped, 't', 'JOIN-14.formula@stopped a different generation formula stops registration replay');
like(slurp_file($sub->logfile, $offset),
	qr/ERROR:.*invoice.*generated expression for column "total"/,
	'JOIN-14.formula@error the diagnostic identifies the table and mismatched column');
my $counts = q{
SELECT (SELECT count(*) FROM ddlsync.managed_tables),
       (SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type = 'register_table'),
       (SELECT count(*) FROM invoice)};
is($sub->safe_psql('postgres', $counts), '0|0|0',
	'JOIN-14.formula@unchanged no registration, forwarded registration or data before repair');

# Fix the unmanaged table and retry the original transaction without skipping.
if ($stopped eq 't')
{
	$sub->safe_psql('postgres',
		'ALTER TABLE invoice ALTER COLUMN total SET EXPRESSION AS (qty * (100))');
	# The new apply worker may have a different identifier quoting policy.
	$sub->safe_psql('postgres', 'ALTER DATABASE postgres SET quote_all_identifiers = on');
	$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sub_invoice ENABLE');
	$sub->poll_query_until('postgres',
		"SELECT ($disabled) OR EXISTS (SELECT FROM ddlsync.managed_tables)")
	  or die 'registration retry did not reach the subscriber';
	die 'registration retry failed' if $sub->safe_psql('postgres', $disabled) eq 't';
}
$pub->wait_for_catchup('sub_invoice');
is($sub->safe_psql('postgres', $counts), '1|1|1',
	'JOIN-14.formula@retry matching formulas allow one registration and one forwarded event');
is($sub->safe_psql('postgres',
	q{SELECT id, qty, bumped, early, encode(marker, 'hex'), total, label, note FROM invoice}),
	'1|3|4|t|01ff|300|x:;|queued',
	'JOIN-14.formula@rows queued DDL and DML replay with matching generated values');

$pub->safe_psql('postgres',
	q{UPDATE invoice SET qty = 0, placed = '2025-03-01 12:00:00+00' WHERE id = 1});
$pub->wait_for_catchup('sub_invoice');
is($sub->safe_psql('postgres',
	q{SELECT qty, bumped, early, total, label FROM invoice}),
	'0|1|f|0|y', 'JOIN-14.formula@update stored and virtual values after retry');

$sub->stop;
$pub->stop;
done_testing();
