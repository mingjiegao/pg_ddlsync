# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $status = '\i tools/status.sql';
my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
my $conn = $pub->connstr . ' dbname=postgres';

# A subscription created offline has no local relation mappings.
$sub->safe_psql('postgres', qq{
CREATE SUBSCRIPTION unrelated CONNECTION '$conn' PUBLICATION p_other
    WITH (connect = false, slot_name = NONE);
CREATE SUBSCRIPTION offline CONNECTION '$conn' PUBLICATION p_ddl, p_biz
    WITH (connect = false, slot_name = NONE);
});
my $report = $sub->safe_psql('postgres', $status);
unlike($report, qr/unrelated/, 'unrelated native subscription is ignored');
like($report, qr/offline\|disabled/, 'disabled subscription');
like($report, qr/ddlsync.ddl_channel\|unknown\|missing mapping/,
	'missing channel mapping is visible even with no registrations');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION offline');
subscribe($pub, $sub, 'live');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1);
});
$pub->wait_for_catchup('live');
$report = $pub->safe_psql('postgres', $status);
like($report, qr/no incoming channel/, 'publisher has no inbound worker');
like($report, qr/public.orders\|[^|]+\|local only\|\{p_biz\}/,
	'qualified publisher table, registration time and publication');
like($report, qr/live\|t\|streaming\|[0-9A-F]+\/[0-9A-F]+/,
	'sender and confirmed slot progress');
$report = $sub->safe_psql('postgres', $status);
like($report, qr/live\|running\|.*\|[0-9A-F]+\/[0-9A-F]+\|0\|0\|0/,
	'subscriber reports applied progress and counters');
like($report, qr/ddlsync.ddl_channel\|unknown\|ready/, 'ready channel');
like($report, qr/public.orders\|[^|]+\|ready/, 'ready business table');

$sub->append_conf('postgresql.conf', 'max_logical_replication_workers = 0');
$sub->restart;
like($sub->safe_psql('postgres', $status), qr/live\|stopped/,
	'an enabled subscription can have no running worker');

$sub->stop;
$pub->stop;
done_testing();
