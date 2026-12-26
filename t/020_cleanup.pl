# Copyright (c) 2026, PostgreSQL Global Development Group

# Age-based cleanup must preserve WAL needed by lagging subscribers.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $source = node('source', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $relay = node('relay', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sink = node('sink');
my @links = ([$source, $relay, 'upstream'], [$relay, $sink, 'downstream']);
subscribe(@$_) for reverse @links;

my $preview = '\i tools/cleanup.sql';
my $apply = "\\set apply on\n$preview";
like($source->safe_psql('postgres', $preview), qr/\|0$/, 'empty preview');
$source->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (6);
});
$source->wait_for_catchup('upstream');
$relay->wait_for_catchup('downstream');
my $count = 'SELECT count(*) FROM ddlsync.ddl_channel';
for my $bad ('0', '-1 day', 'infinity', 'invalid')
{
	my %cases = ('0' => 'zero', '-1 day' => 'negative', infinity => 'infinite', invalid => 'invalid');
	my $case = "OPS-04.$cases{$bad}";
	my ($ret, $stdout, $stderr) =
	  $source->psql('postgres', "\\set retention '$bad'\n$apply");
	isnt($ret, 0, "$case\@reject reject invalid retention $bad");
	like($stderr, qr/retention|interval/, "$case\@error explain invalid policy");
	is($source->safe_psql('postgres', $count), '1',
		"$case\@history preserves history");
	is($source->safe_psql('postgres', 'TABLE orders'), '6', "$case\@rows business row remains");
}

# Pause both links before altering the table. Each link must replay the
# outstanding transaction after its sender has deleted the channel rows.
for my $link (reverse @links)
{
	my (undef, $sub, $name) = @$link;
	$sub->safe_psql('postgres', "ALTER SUBSCRIPTION $name DISABLE");
	$sub->poll_query_until('postgres',
		'SELECT NOT EXISTS (SELECT FROM pg_stat_subscription WHERE pid IS NOT NULL)')
	  or die "worker for $name did not stop";
}
$source->safe_psql('postgres', q{
ALTER TABLE orders ADD COLUMN qty int;
INSERT INTO orders VALUES (7, 3);
});

for my $link (@links)
{
	my ($pub, $sub, $name) = @$link;
	my $role = $name eq 'upstream' ? 'publisher' : 'relay';
	like($pub->safe_psql('postgres', $preview), qr/\|0$/,
		"OPS-03.$role\@recent $name keeps recent rows by default");
	like($pub->safe_psql('postgres', q{
BEGIN;
SELECT current_timestamp - max(stored_at) AS retention FROM ddlsync.ddl_channel \gset
\i tools/cleanup.sql
ROLLBACK;
}), qr/\|1$/, "OPS-03.$role\@cutoff $name excludes the row exactly at the cutoff");
	is($pub->safe_psql('postgres', $count), '2', "OPS-03.$role\@preview $name preview kept both rows");

	my $cleanup = "\\set retention '1 microsecond'\n$apply";
	like($pub->safe_psql('postgres', $cleanup), qr/Deleted 2 channel rows/,
		"OPS-03.$role\@removed $name removed expired rows");
	like($pub->safe_psql('postgres', $cleanup), qr/Deleted 0 channel rows/,
		"OPS-03.$role\@repeat $name repeated cleanup is harmless");
	is($pub->safe_psql('postgres', $count), '0', "OPS-03.$role\@empty $name channel is empty");
	$sub->safe_psql('postgres', "ALTER SUBSCRIPTION $name ENABLE");
	$pub->wait_for_catchup($name);
	is($sub->safe_psql('postgres', 'SELECT id, qty FROM orders ORDER BY id'), "6|\n7|3",
		"OPS-03.$role\@replay replayed the pending DDL and row");
}

$source->safe_psql('postgres', q{
ALTER TABLE orders ADD COLUMN note text;
INSERT INTO orders VALUES (8, 1, 'new');
});
$source->wait_for_catchup('upstream');
$relay->wait_for_catchup('downstream');
for my $n ($source, $relay, $sink)
{
	is($n->safe_psql('postgres', q{
SELECT count(*) FROM ddlsync.managed_tables WHERE relid = 'orders'::regclass
}), '1', 'registration survives cleanup');
	is($n->safe_psql('postgres', 'SELECT note FROM orders WHERE id = 8'),
		'new', 'subsequent DDL and data still replicate');
}
$sink->stop;
$relay->stop;
$source->stop;
done_testing();
