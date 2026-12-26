# Copyright (c) 2026, PostgreSQL Global Development Group

# Include 20 tables in P2. Request the 10,000-table workload explicitly.
use strict;
use warnings FATAL => 'all';
use Test::More;
use Time::HiRes qw(time);
use t::DDLSync qw(node subscribe);

my $mode = $ENV{PG_DDLSYNC_SCALE} // ($ENV{PG_DDLSYNC_LOAD} ? 'smoke' : '');
plan skip_all => 'set PG_DDLSYNC_SCALE=smoke or full for the wide-table workload'
  unless length $mode;
die 'PG_DDLSYNC_SCALE must be smoke or full'
  unless $mode eq 'smoke' || $mode eq 'full';
my $tables = $mode eq 'full' ? 10000 : 20;
my $width = 64;
my $pub = node('source', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sink');
subscribe($pub, $sub, 'scale', undef, 'WITH (disable_on_error = true)');

# Each generated statement group commits separately so the transaction
# does not have to retain relation locks for the entire inventory.
my $columns = join(', ', map { "v$_ int" } 1 .. $width);
my $values = join(', ', map { "%1\$s + $_" } 1 .. $width);
my $start = time;
$pub->safe_psql('postgres', qq{
SELECT format(\$sql\$
    CREATE TABLE wide_%1\$s (id int PRIMARY KEY, $columns);
    CREATE INDEX ON wide_%1\$s (v1);
    CREATE INDEX ON wide_%1\$s (v$width, v1);
    SELECT ddlsync.register_table('wide_%1\$s');
    INSERT INTO wide_%1\$s VALUES (1, $values)
\$sql\$, i) FROM generate_series(1,$tables) i
\\gexec
SELECT format(\$sql\$
    ALTER TABLE wide_%1\$s ADD COLUMN fee int NOT NULL DEFAULT %1\$s;
    INSERT INTO wide_%1\$s VALUES (2, $values, 0)
\$sql\$, i) FROM generate_series(1,$tables) i
\\gexec
});
my $written = time;
$pub->wait_for_catchup('scale');
diag(sprintf('%d tables, %d data columns, write %.3fs, catch-up %.3fs',
	$tables, $width, $written - $start, time - $written));

my $fields = join(' AND ', map { "v$_ = %1\$s + $_" } 1 .. $width);
for my $node ($pub, $sub)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', qq{
SELECT count(*) FROM ddlsync.managed_tables;
SELECT count(*) FROM generate_series(1,$tables) i
JOIN ddlsync.managed_tables m ON m.relid = to_regclass('wide_' || i)
JOIN pg_attribute a ON a.attrelid=m.relid AND a.attname='fee' AND a.attnotnull
JOIN pg_attrdef d ON d.adrelid=m.relid AND d.adnum=a.attnum
WHERE pg_get_expr(d.adbin,d.adrelid) = i::text
  AND (SELECT count(*) FROM pg_index k WHERE k.indrelid=m.relid AND k.indisvalid) = 3
}), "$tables\n$tables", "LOAD-05.$name\@metadata registrations, defaults and valid indexes");
	is($node->safe_psql('postgres', qq{
SELECT format(\$sql\$
    SELECT 'wide_%1\$s' FROM wide_%1\$s
    HAVING count(*) <> 2 OR count(DISTINCT id) FILTER (WHERE
        $fields AND ((id=1 AND fee=%1\$s) OR (id=2 AND fee=0))) <> 2
\$sql\$, i) FROM generate_series(1,$tables) i
\\gexec
}), '', "LOAD-05.$name\@rows historical values and new writes across all columns");
	diag("$name database bytes " . $node->safe_psql('postgres',
		'SELECT pg_database_size(current_database())'));
}
is($sub->safe_psql('postgres', q{
SELECT apply_error_count, sync_table_error_count
FROM pg_stat_subscription_stats WHERE subname = 'scale'}), '0|0', 'LOAD-05.errors@stats no replay errors');
$sub->stop;
$pub->stop;
done_testing();
