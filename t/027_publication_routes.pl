# Copyright (c) 2026, PostgreSQL Global Development Group

# The publisher must keep a route to every subscriber of a managed table.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $tables = q{
CREATE SCHEMA app;
CREATE TABLE app.sales (id int PRIMARY KEY, qty int DEFAULT 9);
CREATE TABLE app.payments (id int PRIMARY KEY);
};
my $pub = node('pub', $tables . q{
CREATE PUBLICATION p_biz FOR TABLE app.sales, app.payments;
CREATE PUBLICATION p_schema;
CREATE PUBLICATION p_all FOR ALL TABLES EXCEPT (TABLE app.sales, app.payments);
});
my $sub = node('sub', $tables);
subscribe($pub, $sub, 'route_sub', 'p_ddl, p_biz, p_schema, p_all');
$pub->safe_psql('postgres', q{SELECT ddlsync.register_table('app.sales')});
$pub->wait_for_catchup('route_sub');

sub reject
{
	my ($sql, $slot, $variant) = @_;
	my $tag = sub { $variant ? "ROUTE-04.$variant\@$_[0] " : '' };
	my ($ret, $out, $err) = $pub->psql('postgres', $sql);
	isnt($ret, 0, $tag->('rejected') . "reject $sql") or BAIL_OUT('lost the last route');
	like($err, qr/registered table "app.sales".*ddlsync.unregister_table/s,
		$tag->('diagnostic') . 'the error identifies the table and explains how to detach it');
	like($err, qr/slot "\Q$slot\E"/, $tag->('slot') . 'the error names the affected slot')
	  if defined $slot;
}

reject('ALTER PUBLICATION p_biz DROP TABLE app.sales');
reject('ALTER PUBLICATION p_biz SET TABLE app.payments');
reject('ALTER PUBLICATION p_biz RENAME TO p_new');
reject('DROP PUBLICATION p_biz');
$pub->safe_psql('postgres', q{
CREATE ROLE pub_owner SUPERUSER;
ALTER PUBLICATION p_biz OWNER TO pub_owner;
});
reject('DROP OWNED BY pub_owner');
$pub->safe_psql('postgres', q{
ALTER PUBLICATION p_biz OWNER TO CURRENT_USER;
DROP ROLE pub_owner;
});

# A different subscription taking this table cannot cover route_sub.
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_side FOR TABLE app.sales');
my $side = node('side', $tables);
subscribe($pub, $side, 'side_sub', 'p_ddl, p_side');
$pub->safe_psql('postgres', q{SELECT ddlsync.refresh_table('app.sales')});
$pub->wait_for_catchup('side_sub');
reject('ALTER PUBLICATION p_biz DROP TABLE app.sales', 'route_sub', 'drop-member');
reject('ALTER PUBLICATION p_biz SET TABLE app.payments', 'route_sub', 'set-members');
reject('ALTER PUBLICATION p_side RENAME TO other', 'side_sub', 'rename');
reject('DROP PUBLICATION p_side', 'side_sub', 'drop-publication');
reject('DROP PUBLICATION p_biz, p_side');

$pub->safe_psql('postgres', q{
CREATE INDEX old_index ON app.sales (id);
INSERT INTO app.sales (id) VALUES (0);
ALTER PUBLICATION p_schema ADD TABLES IN SCHEMA app;
ALTER PUBLICATION p_biz DROP TABLE app.sales;
});
reject('ALTER PUBLICATION p_schema DROP TABLES IN SCHEMA app', 'route_sub');
reject('ALTER PUBLICATION p_schema SET TABLE app.payments', 'route_sub');

# Replacing the schema route with an all-tables route is safe. A later
# failing statement must roll back the whole transaction.
$pub->safe_psql('postgres', 'ALTER PUBLICATION p_all SET ALL TABLES');
reject(q{BEGIN;
ALTER PUBLICATION p_schema DROP TABLES IN SCHEMA app;
ALTER PUBLICATION p_all SET ALL TABLES EXCEPT (TABLE app.sales);
COMMIT}, 'route_sub');

# Both removals are independently safe. The second must see the first
# commit even with a transaction snapshot taken while both routes existed.
my $holder = $pub->background_psql('postgres');
my $holder_pid = $holder->query_safe('SELECT pg_backend_pid()');
my $order = 0;
for my $level ('READ COMMITTED', 'REPEATABLE READ')
{
	my $variant = lc($level);
	$variant =~ tr/ /-/;
	$pub->safe_psql('postgres', 'ALTER PUBLICATION p_schema ADD TABLES IN SCHEMA app')
	  if $order;
	my $waiting = $pub->background_psql('postgres', on_error_stop => 0);
	my $waiting_pid = $waiting->query_safe('SELECT pg_backend_pid()');
	$waiting->query_safe("BEGIN ISOLATION LEVEL $level; SELECT 1");
	$holder->query_safe('BEGIN; ALTER PUBLICATION p_schema DROP TABLES IN SCHEMA app');
	$waiting->query_until(qr/starting/, "\\echo starting\n"
		. "ALTER PUBLICATION p_all SET ALL TABLES EXCEPT (TABLE app.sales);\n");
	ok($pub->poll_query_until('postgres',
		"SELECT $holder_pid = ANY(pg_blocking_pids($waiting_pid))"),
		"CON-04.$variant\@wait second publication change waits for the first")
	  or die 'concurrent publication removals did not serialize';
	$holder->query_safe('COMMIT');
	is(scalar $waiting->query(q{\echo :SQLSTATE}), '55000',
		"CON-04.$variant\@rejected the second removal fails after the first commits");
	$waiting->quit;
	$order++;
	my $value = 9 + $order;
	$pub->safe_psql('postgres', qq{
ALTER TABLE app.sales ALTER COLUMN qty SET DEFAULT $value;
INSERT INTO app.sales (id) VALUES ($order);
});
	$pub->wait_for_catchup('route_sub');
	is($sub->safe_psql('postgres', qq{
SELECT pg_get_expr(adbin, adrelid), qty FROM pg_attrdef, app.sales
WHERE adrelid = 'app.sales'::regclass AND id = $order}),
		"$value|$value", "CON-04.$variant\@rows the remaining route delivers DDL and data");
}
$holder->quit;

$pub->safe_psql('postgres', q{
CREATE PUBLICATION p_extra FOR TABLE app.sales;
ALTER PUBLICATION p_extra RENAME TO p_renamed;
DROP PUBLICATION p_renamed;
});
reject('ALTER PUBLICATION p_all SET ALL TABLES EXCEPT (TABLE app.sales)',
	'route_sub', 'exclude');

$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE app.sales ALTER COLUMN qty SET DEFAULT 42;
INSERT INTO app.sales (id) VALUES (3);
COMMIT;
});
my $check = q{
SELECT pg_get_expr(adbin, adrelid), qty
FROM pg_attrdef, app.sales WHERE adrelid = 'app.sales'::regclass AND id = 3};
$pub->wait_for_catchup('route_sub');
$pub->wait_for_catchup('side_sub');
for my $node ($sub, $side)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', $check), '42|42',
		"ROUTE-05.publisher-removal\@rows-$name both the default and the new row still arrive");
	is($node->safe_psql('postgres', q{
SELECT to_regclass('app.old_index'), array_agg(qty ORDER BY id) FROM app.sales}),
		'app.old_index|{9,10,11,42}',
		"ROUTE-05.publisher-removal\@columns-$name definitions and rows before and after the switch");
}

# Release a nested change, then roll back its parent. The next DDL must use
# the old publication set. Retry the switch and commit DDL on the new route.
my $switch = q{
ALTER PUBLICATION p_schema ADD TABLES IN SCHEMA app;
ALTER PUBLICATION p_all SET ALL TABLES EXCEPT (TABLE app.sales)};
$pub->safe_psql('postgres', qq{
BEGIN;
SAVEPOINT trial;
SAVEPOINT inner_change;
$switch;
ALTER TABLE app.sales ADD COLUMN discarded int;
RELEASE inner_change;
ROLLBACK TO trial;
ALTER TABLE app.sales ADD COLUMN original int DEFAULT 5;
COMMIT;
BEGIN;
$switch;
ALTER TABLE app.sales ADD COLUMN switched int DEFAULT 7;
INSERT INTO app.sales (id) VALUES (4);
COMMIT});
is($pub->safe_psql('postgres', q{
SELECT ddl_sql LIKE '%original%', pub_names @> ARRAY['p_side'],
       'p_all' = ANY(pub_names), 'p_schema' = ANY(pub_names)
FROM ddlsync.ddl_channel WHERE table_name='sales' AND ddl_sql LIKE '%ADD COLUMN%'
ORDER BY 1 DESC}), "t|t|t|f\nf|t|f|t",
	'ROUTE-17.rollback@events only committed events use their respective publications');
$pub->wait_for_catchup($_) for qw(route_sub side_sub);
for my $node ($sub, $side)
{
	is($node->safe_psql('postgres', 'SELECT * FROM app.sales WHERE id IN (0,4) ORDER BY id'),
		"0|9|5|7\n4|42|5|7", "ROUTE-17.switch\@rows-" . $node->name . " original and new rows match");
}

$pub->safe_psql('postgres', q{SELECT ddlsync.unregister_table('app.sales')});
$pub->wait_for_catchup('route_sub');
$pub->wait_for_catchup('side_sub');
$pub->safe_psql('postgres', q{
ALTER PUBLICATION p_schema DROP TABLES IN SCHEMA app;
ALTER PUBLICATION p_side RENAME TO p_detached;
DROP PUBLICATION p_detached;
});
for my $node ($sub, $side)
{
	is($node->safe_psql('postgres', 'SELECT count(*) FROM ddlsync.managed_tables'),
		'0', 'unregistration arrives before detaching the last route');
	$node->stop;
}

$pub->stop;
done_testing();
