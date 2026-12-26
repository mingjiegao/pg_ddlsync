# Copyright (c) 2026, PostgreSQL Global Development Group

# Keep the key set and the lag window bounded even on a multi-day run.
use strict;
use warnings FATAL => 'all';
use Test::More;
use IPC::Run;
use List::Util qw(min);
use Time::HiRes qw(time sleep);
use PostgreSQL::Test::Utils;
use t::DDLSync qw(node subscribe check_payment);

plan skip_all => 'set PG_DDLSYNC_LOAD=1 to run the P2 workloads'
  unless $ENV{PG_DDLSYNC_LOAD};

my $seconds = $ENV{PG_DDLSYNC_SOAK_SECONDS} // 6;
my $interval = $ENV{PG_DDLSYNC_PAUSE_INTERVAL} // 0;
my $count = $ENV{PG_DDLSYNC_SUBSCRIBERS} // 2;
my $rate = $ENV{PG_DDLSYNC_SOAK_TPS} // 200;
die 'Need at least 4 seconds, 2 subscribers and 10 transactions per second'
  unless $seconds =~ /^\d+$/ && $seconds >= 4 && $count =~ /^\d+$/ && $count >= 2
  && $rate =~ /^\d+$/ && $rate >= 10;

die 'Pause interval must be 0 or at least 4 seconds and allow two cycles'
  unless $interval =~ /^\d+$/ && (!$interval || ($interval >= 4 && 2 * $interval <= $seconds));

sub cluster
{
	my ($name, $extra) = @_;
	my $node = node($name, 'CREATE TABLE payments(id int PRIMARY KEY)');
	# TAP normally disables vacuum and logs every statement.
	$node->append_conf('postgresql.conf', "autovacuum = on\nlog_statement = none\n$extra");
	$node->restart;
	return $node;
}

my $slots = $count + 8;
my $connections = $slots + 16;
my $pub = cluster('source', "max_replication_slots = $slots
max_wal_senders = $slots
max_connections = $connections");
$pub->safe_psql('postgres', q{
CREATE ROLE owner LOGIN;
GRANT CREATE ON SCHEMA public TO owner;
CREATE PUBLICATION p_biz FOR ALL TABLES});
my @dest;
for my $i (1 .. $count)
{
	my $sub = cluster("sink$i", '');
	subscribe($pub, $sub, $sub->name, undef, 'WITH (disable_on_error = true)');
	push @dest, $sub;
}
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('payments');
SET ROLE owner;
CREATE TABLE orders(id int PRIMARY KEY, qty bigint NOT NULL, fee int DEFAULT 0);
RESET ROLE;
SELECT ddlsync.register_table('orders');
INSERT INTO orders SELECT i,0 FROM generate_series(1,1024) i;
CREATE INDEX by_qty ON orders(qty);
INSERT INTO payments VALUES (0)});
check_payment($_, $_->name, 0) for @dest;

my $slow = $dest[-1];
my $slot = $slow->name;
sub pause_slow
{
	$slow->safe_psql('postgres', "ALTER SUBSCRIPTION $slot DISABLE");
	$pub->poll_query_until('postgres',
		"SELECT NOT active FROM pg_replication_slots WHERE slot_name = '$slot'")
	  or die "failed to pause $slot";
}
pause_slow();

# Each writer updates its own stripe. Sample about 50k transactions on long
# runs so latency logging stays affordable.
my $dir = PostgreSQL::Test::Utils::tempdir();
append_to_file("$dir/write.sql", q{
\set id 4 * random(0,255) + :client_id + 1
UPDATE orders SET qty=qty+1 WHERE id=:id;
});
my $fraction = min(1, 50000 / ($seconds * $rate));
my @cmd = ('pgbench', qw(-n -c 4 -U owner -l), "--log-prefix=$dir/latency",
	"--sampling-rate=$fraction", '-T', $seconds, '-R', $rate, '-f', "$dir/write.sql",
	$pub->connstr('postgres'));
my ($out, $err);
my $lsn = $pub->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()');
diag("LOAD-04.soak $seconds seconds, $count destinations, target $rate transactions/s");
my $start = time;
my $writers = IPC::Run::start(\@cmd, '>', \$out, '2>', \$err,
	IPC::Run::timeout($seconds + $PostgreSQL::Test::Utils::timeout_default));
$pub->poll_query_until('postgres', 'SELECT bool_or(qty > 0) FROM orders')
  or die "no writer activity: $err";

my ($round, $cycles) = (0, 0);
my $period = $interval || $seconds;
my $paused_at = $start;
my $lag = min(60, $period / 2);
my $next_pause = $start + $period;
my $owner = $pub->background_psql('postgres');
$owner->set_query_timer_restart();
my (@ddl, @locks);
while (time - $start < $seconds)
{
	++$round;
	my $before = time;
	# Time the same table lock that ALTER COLUMN SET DEFAULT requires.
	my ($lock, $memory) = split /\|/, $owner->query_safe(qq{
BEGIN;
SET LOCAL ROLE owner;
SELECT clock_timestamp() AS started \\gset
LOCK TABLE orders IN ACCESS EXCLUSIVE MODE;
SELECT (1e6 * extract(epoch FROM clock_timestamp() - :'started'::timestamptz))::bigint AS lock_us \\gset
ALTER TABLE orders ALTER COLUMN fee SET DEFAULT $round;
DROP INDEX by_qty;
CREATE INDEX by_qty ON orders(qty);
COMMIT;
SELECT :lock_us, sum(total_bytes) FROM pg_backend_memory_contexts}, verbose => 0);
	push @ddl, int(1e6 * (time - $before));
	push @locks, $lock;
	my $pause = min(30, $period / 4, $seconds - (time - $start));
	sleep($pause) if $pause > 0;
	$writers->pump_nb;

	my $stats = $pub->safe_psql('postgres', qq{
SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '$lsn'),
       max(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)),
       max(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)),
       pg_database_size(current_database()),
       (SELECT sum(read_bytes) FROM pg_stat_io),
       (SELECT sum(write_bytes) FROM pg_stat_io)
FROM pg_replication_slots WHERE slot_type='logical'});
	diag("round $round bytes (WAL|max backlog|max retained|database|read|written|DDL backend) $stats|$memory");
	if (defined $paused_at && time - $paused_at >= $lag)
	{
		++$cycles;
		$pub->safe_psql('postgres', "INSERT INTO payments VALUES ($cycles)");
		check_payment($dest[0], $dest[0]->name, $cycles);
		my $tag = $cycles == 1 ? 'LOAD-04.soak@lag ' : '';
		is($slow->safe_psql('postgres', 'SELECT count(*) FROM payments'), $cycles,
			$tag . 'paused destination is behind a live destination');
		my $resume = time;
		$slow->safe_psql('postgres', "ALTER SUBSCRIPTION $slot ENABLE");
		check_payment($slow, $slot, $cycles);
		diag(sprintf('%s cycle %d paused %.3fs, backlog drained to marker in %.3fs',
			$slot, $cycles, $resume - $paused_at, time - $resume));
		$paused_at = undef;
	}
	elsif (!defined $paused_at && $interval && time >= $next_pause
		&& time + $lag < $start + $seconds)
	{
		pause_slow();
		$paused_at = time;
		$next_pause = $paused_at + $period;
	}
	last unless $writers->pumpable;
}
$owner->quit;
$writers->finish or die "pgbench failed: $err";
ok($cycles >= ($interval ? 2 : 1) && $round >= 2,
	'LOAD-04.soak@cycles repeated migrations and resumed the slow destination');
$slow->safe_psql('postgres', "ALTER SUBSCRIPTION $slot ENABLE") if defined $paused_at;
like($out, qr/number of failed transactions: 0 /, 'LOAD-04.soak@writers no writer failures');
my ($commits) = $out =~ /number of transactions actually processed: (\d+)/;
die "missing pgbench transaction count: $out" unless $commits;

sub latency
{
	my ($label, @samples) = @_;
	@samples = sort { $a <=> $b } @samples;
	die "no latency samples for $label" unless @samples;
	diag(sprintf('%s (%d samples) p50/p95/p99 %d/%d/%d us', $label, scalar @samples,
		map { $samples[int(($_ * @samples - 1) / 100)] } 50, 95, 99));
}
my ($file) = glob("$dir/latency.*");
open my $log, '<', $file or die "pgbench latency log: $!";
latency('writers', map { (split)[2] } <$log>);
close $log;
latency('table lock acquisition', @locks);
latency('migration', @ddl);

my $drain = time;
my $marker = $cycles + 1;
$pub->safe_psql('postgres',
	"INSERT INTO orders(id,qty) VALUES (1025,0); INSERT INTO payments VALUES ($marker)");
check_payment($_, $_->name, $marker) for @dest;
diag(sprintf('%d commits, final all-destination catch-up %.3fs', $commits, time - $drain));
my $rows = 'SELECT * FROM orders ORDER BY id';
my $expected = $pub->safe_psql('postgres', $rows);
is($pub->safe_psql('postgres', qq{
SELECT count(*), sum(qty), count(DISTINCT id%4) FILTER (WHERE qty>0),
       count(*) FILTER (WHERE fee=CASE WHEN id=1025 THEN $round ELSE 0 END) FROM orders}),
	"1025|$commits|4|1025", 'LOAD-04.soak@totals all writer increments and final default accounted for');

for my $node ($pub, @dest)
{
	my $name = $node->name;
	# Extra subscribers are still checked without changing the fixed matrix.
	my $site = $node == $pub ? 'source' : $node == $slow ? 'slow'
	  : $node == $dest[0] ? 'live' : undef;
	my $tag = sub { defined $site ? "LOAD-04.soak\@$_[0]-$site " : '' };
	is($node->safe_psql('postgres', q{
SELECT string_agg(attname || ' ' || format_type(atttypid,atttypmod), ',' ORDER BY attnum)
FROM pg_attribute WHERE attrelid='orders'::regclass AND attnum>0 AND NOT attisdropped;
SELECT pg_get_expr(adbin,adrelid) FROM pg_attrdef
WHERE adrelid='orders'::regclass AND adnum=3;
SELECT pg_get_indexdef(indexrelid) FROM pg_index
WHERE indrelid='orders'::regclass AND indisvalid ORDER BY indisprimary DESC;
SELECT count(*) FROM ddlsync.managed_tables WHERE relid IN ('payments'::regclass, 'orders'::regclass)}),
		"id integer,qty bigint,fee integer\n$round\n"
		  . "CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)\n"
		  . "CREATE INDEX by_qty ON public.orders USING btree (qty)\n2",
		$tag->('schema') . "registrations, default and rebuilt index on $name");
	next if $node == $pub;
	is($node->safe_psql('postgres', $rows), $expected, $tag->('rows') . "all rows on $name");
	is($node->safe_psql('postgres', q{
SELECT apply_error_count + sync_table_error_count + confl_update_missing
FROM pg_stat_subscription_stats}), 0, $tag->('errors') . "no apply failures or missing updates on $name");
}
$_->stop for reverse @dest;
$pub->stop;
done_testing();
