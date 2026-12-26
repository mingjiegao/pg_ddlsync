# Copyright (c) 2026, PostgreSQL Global Development Group

# The subscriber must compute its own generated values.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $stored = q{(publish_generated_columns = 'stored')};
my $pub = node('pub', "CREATE PUBLICATION p_biz FOR ALL TABLES WITH $stored");
my $sub = node('sub');
subscribe($pub, $sub, 'sub_generated');

sub reject
{
	my ($sql, $publication, $table, $label) = @_;
	my ($ret, $stdout, $stderr) = $pub->psql('postgres', $sql);
	isnt($ret, 0, "reject $sql")
	  or BAIL_OUT('incompatible generated column publication was accepted');
	like($stderr, qr/\Q$publication\E.*\Qpublic.$table\E.*total/,
		$label ? "$label\@error" : 'diagnostic identifies the publication, table and stored column');
}

my $formula = 'total int GENERATED ALWAYS AS (qty * 100) STORED';
$pub->safe_psql('postgres', qq{
CREATE TABLE invoice (id int PRIMARY KEY, qty int, $formula);
CREATE TABLE orders (id int PRIMARY KEY, qty int);
});
reject(q{SELECT ddlsync.register_table('invoice')}, 'p_biz', 'invoice', 'MIX-12.registration');
is($pub->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM ddlsync.managed_tables),
       (SELECT count(*) FROM ddlsync.ddl_channel)}), '0|0',
	'MIX-12.registration@unchanged leaves no registration or event');

$pub->safe_psql('postgres', q{SELECT ddlsync.register_table('orders')});
my $alter = "ALTER TABLE orders ADD COLUMN $formula";
reject($alter, 'p_biz', 'orders', 'MIX-12.change-column');
is($pub->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM pg_attribute
        WHERE attrelid = 'orders'::regclass AND attname = 'total'),
       (SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type = 'ddl')}), '0|0',
	'MIX-12.change-column@unchanged rejects ADD COLUMN and leaves no column or event');

$pub->safe_psql('postgres', q{
ALTER PUBLICATION p_biz SET (publish_generated_columns = 'none');
SELECT ddlsync.register_table('invoice');
});
reject("ALTER PUBLICATION p_biz SET $stored", 'p_biz', 'invoice', 'MIX-12.change-publication');
is($pub->safe_psql('postgres', q{
SELECT pubgencols FROM pg_publication WHERE pubname = 'p_biz'}), 'n',
	'MIX-12.change-publication@unchanged rolls back the incompatible option');
reject("CREATE PUBLICATION p_other FOR TABLE invoice WITH $stored",
	'p_other', 'invoice');
$pub->safe_psql('postgres', "CREATE PUBLICATION p_other WITH $stored");
reject('ALTER PUBLICATION p_other ADD TABLE invoice', 'p_other', 'invoice');
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_publication_tables WHERE pubname = 'p_other'}), '0',
	'MIX-12.change-publication@membership incompatible publication membership rolls back');

# An explicit column list overrides publish_generated_columns = 'none'.
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_list');
for my $members ('invoice (id, qty, total)', 'invoice WHERE (qty > 0)')
{
	my ($ret, $out, $err) = $pub->psql('postgres',
		"ALTER PUBLICATION p_list ADD TABLE $members");
	isnt($ret, 0, "reject $members after registration");
	like($err, qr/p_list.*row filter or column list.*invoice/,
		'failed change identifies the publication and table');
}
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_publication_tables WHERE pubname = 'p_list'}), '0',
	'rejected column list and filter leave no membership');

$pub->safe_psql('postgres', $alter);
for my $table ('invoice', 'orders')
{
	my $label = $table eq 'invoice' ? 'MIX-12.registration' : 'MIX-12.change-column';
	$pub->safe_psql('postgres', "INSERT INTO $table (id, qty) VALUES (1, 3)");
	$pub->wait_for_catchup('sub_generated');
	is($sub->safe_psql('postgres', "SELECT total FROM $table"), '300',
		"$label\@insert $table computes its own generated value after insert");
	$pub->safe_psql('postgres', "UPDATE $table SET qty = 7 WHERE id = 1");
	$pub->wait_for_catchup('sub_generated');
	is($sub->safe_psql('postgres', "SELECT total FROM $table"), '700',
		"$label\@update $table recomputes the generated value after update");
}

$sub->stop;
$pub->stop;
done_testing();
