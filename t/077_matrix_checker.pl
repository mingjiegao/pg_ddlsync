# Copyright (c) 2026, PostgreSQL Global Development Group

# An ID can still be present when an assertion on one node disappears.
use strict;
use warnings FATAL => 'all';
use Cwd qw(getcwd);
use File::Temp qw(tempdir);
use IPC::Run qw(run);
use PostgreSQL::Test::Utils ();
use Test::More;

my $root = getcwd();
my $work = tempdir(CLEANUP => 1);
chdir $work or die $!;
open my $matrix, '>', 'TEST_MATRIX.md' or die $!;
print $matrix <<'MATRIX';
| ID | Priority | Action | Run | Checks | Expected result |
| SAMPLE-01 | P0 | Change | base | pub, sub | Both nodes agree. |
| ID | Priority | Action | Run | Expected result |
| SAMPLE-02 | P2 | Load | base | Writes arrive. |
| ID | Priority | Action | live | undo | Checks | Expected result |
| SAMPLE-03 | P2 | Alter | S | — | data | Existing rows agree. |
MATRIX
close $matrix;

sub check
{
	my ($extra, $expected, $name) = @_;
	open my $log, '>', 'regress_log_001_sample' or die $!;
	print $log "ok 1 - SAMPLE-01.base\@pub\n$extra\n";
	close $log;
	my ($out, $err);
	my $ok = run [$^X, "$root/tools/check_matrix.pl", '.'], '>', \$out, '2>', \$err;
	is($ok ? 1 : 0, $expected ? 0 : 1, $name) or diag($out, $err);
	like($out . $err, $expected, "$name diagnostic") if $expected;
}

local $ENV{PG_DDLSYNC_LOAD} = 0;
my $sub = 'ok 2 - SAMPLE-01.base@sub';
my $example = 0;
check($sub, undef, 'complete checks');
for my $line ('ok 2 - SAMPLE-01.base', 'not ok 2 - SAMPLE-01.base@sub',
	"$sub # SKIP", "$sub # TODO", "# $sub")
{
	check($line, qr/Missing observations: SAMPLE-01\.base\@sub/, "incomplete example " . ++$example);
}
check("$sub.unknown", qr/Unknown IDs/, 'unknown observation suffix');
check("$sub SAMPLE-01.base\@pub", qr/multiple observations/, 'two observations on one assertion');
check("$sub\nok 3 - SAMPLE-01.base\@sub", qr/Duplicate observations/, 'duplicate');
check("$sub\nok 3 - SAMPLE-01.base\@other", qr/Unknown IDs/, 'unexpected check');
$ENV{PG_DDLSYNC_LOAD} = 1;
check($sub, qr/Missing IDs: SAMPLE-02\.base/, 'load coverage enabled');
my $load = "$sub\nok 3 - SAMPLE-02.base";
check($load, qr/Missing observations: SAMPLE-03\.live\@data/, 'missing grid observation');
check("$load\nok 4 - SAMPLE-03.live\@data", undef, 'applicable grid stage covered');
chdir $root or die $!;
done_testing();
