# Copyright (c) 2026, PostgreSQL Global Development Group

# Run from the extension root after a successful full "make check".
# Count IDs in passing TAP descriptions, including table-driven subtests.
use strict;
use warnings FATAL => 'all';
use utf8;

my $logdir = shift // 'tmp_check/log';
my (%rows, %priority, %seen);
my @stages;

open my $matrix, '<:encoding(UTF-8)', 'TEST_MATRIX.md' or die "TEST_MATRIX.md: $!";
while (<$matrix>)
{
	next unless /^\|\s*(?:ID|[A-Z]+-\d+)\s*\|/;
	my (undef, $row, $level, undef, @cells) = split /\s*\|\s*/;
	if ($row eq 'ID')
	{
		@stages = $cells[0] eq 'Run' ? () : @cells[0 .. $#cells - 1];
		next;
	}
	die "Duplicate matrix row $row\n" if $rows{$row}++;
	die "Invalid priority for $row\n" unless $level =~ /^P[012]$/;
	my @keys;
	if (@stages)
	{
		for my $i (0 .. $#stages)
		{
			next if $cells[$i] eq '—';
			die "$row: unknown outcome $cells[$i]\n" unless $cells[$i] =~ /^[SRLU]$/;
			push @keys, $stages[$i];
		}
	}
	else
	{
		@keys = split /,\s*/, $cells[0];
	}
	for my $key (@keys)
	{
		die "Invalid key for $row: $key\n" unless $key =~ /^[a-z][a-z0-9-]*$/;
		my $id = "$row.$key";
		die "Duplicate case $id\n" if exists $priority{$id};
		$priority{$id} = $level;
	}
}
close $matrix;
die "No cases found in TEST_MATRIX.md\n" unless %priority;

opendir my $dir, $logdir or die "$logdir: $! (run the full TAP suite first)\n";
for my $file (grep { /^regress_log_\d+/ } readdir $dir)
{
	open my $log, '<', "$logdir/$file" or die "$file: $!";
	while (<$log>)
	{
		# Exclude diagnostics, skipped assertions and failed tests.
		next unless /^(?:\[[^]]+\]\([^)]+\))?\s*ok \d+ - (.*)/;
		my $label = $1;
		next if $label =~ /#\s*(?:SKIP|TODO)\b/i;
		$seen{$1} = 1 while $label =~ /\b([A-Z]+-\d+\.[a-z0-9-]+)\b/g;
	}
	close $log;
}
closedir $dir;
die "No matrix IDs found in $logdir\n" unless %seen;

my @unknown = sort grep { !exists $priority{$_} } keys %seen;
my $load = $ENV{PG_DDLSYNC_LOAD};
my @required = grep { $load || $priority{$_} ne 'P2' } keys %priority;
my @missing = sort grep { !$seen{$_} } @required;
my $levels = $load ? 'P0, P1 and P2' : 'P0 and P1';
printf "%d/%d $levels cases observed in passing TAP results\n",
  scalar(@required) - scalar(@missing), scalar @required;
print "Unknown IDs: @unknown\n" if @unknown;
print "Missing IDs: @missing\n" if @missing;
exit(@unknown || @missing ? 1 : 0);
