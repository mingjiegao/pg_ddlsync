# Copyright (c) 2026, PostgreSQL Global Development Group

# Run from the extension root after a successful full "make check".
# Count IDs in passing TAP descriptions, including table-driven subtests.
use strict;
use warnings FATAL => 'all';
use utf8;

my $logdir = shift // 'tmp_check/log';
my (%rows, %priority, %seen, %checks);
my $has_checks;
my @stages;

open my $matrix, '<:encoding(UTF-8)', 'TEST_MATRIX.md' or die "TEST_MATRIX.md: $!";
while (<$matrix>)
{
	next unless /^\|\s*(?:ID|[A-Z]+-\d+)\s*\|/;
	my (undef, $row, $level, undef, @cells) = split /\s*\|\s*/;
	pop @cells;  # Expected result
	if ($row eq 'ID')
	{
		$has_checks = $cells[-1] eq 'Checks';
		pop @cells if $has_checks;
		@stages = $cells[0] eq 'Run' ? () : @cells;
		next;
	}
	die "Duplicate matrix row $row\n" if $rows{$row}++;
	die "Invalid priority for $row\n" unless $level =~ /^P[012]$/;
	my $required = $has_checks ? pop @cells : '—';
	die "$row: wrong number of columns\n" unless @cells == (@stages || 1);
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
		if ($required ne '—')
		{
			die "Missing checks for $row\n" unless length $required;
			for my $check (split /,\s*/, $required)
			{
				die "Invalid check for $row: $check\n" unless $check =~ /^[a-z][a-z0-9-]*$/;
				my $name = "$id\@$check";
				die "Duplicate check $name\n" if exists $checks{$name};
				$checks{$name} = $id;
			}
		}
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
		my $named = 0;
		while ($label =~ /\b([A-Z]+-\d+\.[a-z0-9-]+)\b(\@\S*)?/g)
		{
			$seen{$1} = 1;
			next unless defined $2;
			die "$file: multiple observations on one assertion: $label\n" if $named++;
			$seen{"$1$2"}++;
		}
	}
	close $log;
}
closedir $dir;
die "No matrix IDs found in $logdir\n" unless %seen;

my @unknown = sort grep { !exists $priority{$_} && !exists $checks{$_} } keys %seen;
my $load = $ENV{PG_DDLSYNC_LOAD};
my @required = grep { $load || $priority{$_} ne 'P2' } keys %priority;
my @evidence = grep { $load || $priority{$checks{$_}} ne 'P2' } keys %checks;
my @missing_checks = sort grep { !$seen{$_} } @evidence;
my @duplicate = sort grep { ($seen{$_} // 0) > 1 } keys %checks;
my %incomplete = map { $checks{$_} => 1 } (@missing_checks, @duplicate);
my @missing = sort grep { !$seen{$_} || $incomplete{$_} } @required;
my $levels = $load ? 'P0, P1 and P2' : 'P0 and P1';
printf "%d/%d $levels cases observed in passing TAP results\n",
  scalar(@required) - scalar(@missing), scalar @required;
printf "%d/%d required observations present\n",
  scalar(@evidence) - scalar(@missing_checks), scalar @evidence if @evidence;
print "Missing observations: @missing_checks\n" if @missing_checks;
print "Duplicate observations: @duplicate\n" if @duplicate;
print "Unknown IDs: @unknown\n" if @unknown;
print "Missing IDs: @missing\n" if @missing;
exit(@unknown || @missing || @duplicate ? 1 : 0);
