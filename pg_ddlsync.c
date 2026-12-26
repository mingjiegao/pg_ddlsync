/*-------------------------------------------------------------------------
 *
 * pg_ddlsync.c
 *	  Explicitly registered table DDL tracking and replay over native
 *	  PostgreSQL logical replication.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/relation.h"
#include "access/relscan.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/transam.h"
#include "access/tupdesc.h"
#include "access/xact.h"
#include "access/xlog.h"
#include "catalog/dependency.h"
#include "catalog/index.h"
#include "catalog/namespace.h"
#include "catalog/objectaccess.h"
#include "catalog/objectaddress.h"
#include "catalog/partition.h"
#include "catalog/pg_am_d.h"
#include "catalog/pg_attrdef.h"
#include "catalog/pg_constraint.h"
#include "catalog/pg_depend.h"
#include "catalog/pg_enum.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_index.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_namespace_d.h"
#include "catalog/pg_operator_d.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_publication.h"
#include "catalog/pg_publication_rel.h"
#include "catalog/pg_sequence.h"
#include "catalog/pg_subscription.h"
#include "catalog/pg_subscription_rel.h"
#include "catalog/pg_type.h"
#include "commands/comment.h"
#include "commands/defrem.h"
#include "commands/extension.h"
#include "commands/sequence.h"
#include "commands/subscriptioncmds.h"
#include "commands/tablecmds.h"
#include "common/string.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "mb/pg_wchar.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "nodes/parsenodes.h"
#include "nodes/primnodes.h"
#include "optimizer/optimizer.h"
#include "parser/parse_coerce.h"
#include "parser/parse_collate.h"
#include "parser/parse_type.h"
#include "parser/parser.h"
#include "replication/slot.h"
#include "replication/walsender.h"
#include "replication/walsender_private.h"
#include "replication/worker_internal.h"
#include "rewrite/rewriteHandler.h"
#include "storage/lmgr.h"
#include "storage/lwlock.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "storage/spin.h"
#include "tcop/utility.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/backend_status.h"
#include "utils/builtins.h"
#include "utils/bytea.h"
#include "utils/float.h"
#include "utils/fmgroids.h"
#include "utils/fmgrprotos.h"
#include "utils/formatting.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_locale.h"
#include "utils/rel.h"
#include "utils/ruleutils.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"
#include "utils/typcache.h"
#include "utils/uuid.h"
#include "utils/varlena.h"

PG_MODULE_MAGIC_EXT(
					.name = "pg_ddlsync",
					.version = PG_VERSION
);

PG_FUNCTION_INFO_V1(ddlsync_tableam_handler);
PG_FUNCTION_INFO_V1(ddlsync_local_node_id);
PG_FUNCTION_INFO_V1(ddlsync_exclude_internal_tables);
PG_FUNCTION_INFO_V1(ddlsync_register_table);
PG_FUNCTION_INFO_V1(ddlsync_unregister_table);
PG_FUNCTION_INFO_V1(ddlsync_refresh_table);
PG_FUNCTION_INFO_V1(ddlsync_check_downstream);

#define DDLSYNC_SCHEMA			"ddlsync"
#define DDLSYNC_CHANNEL			"ddl_channel"
#define DDLSYNC_REGISTRY		"managed_tables"
#define DDLSYNC_PUBLICATION		"p_ddl"
/* Version 2 renders monetary constants in the C locale. */
#define DDLSYNC_PROTOCOL		2
#define DDLSYNC_SEARCH_PATH		"pg_catalog"

typedef enum DDLOperation
{
	DDL_UNSUPPORTED = 0,
	DDL_REGISTER_TABLE,
	DDL_UNREGISTER_TABLE,
	DDL_DROP_TABLE,
	DDL_CHECK_ENUMS,
	DDL_EXEC
} DDLOperation;

static const char *const ddl_operation_names[] = {
	[DDL_REGISTER_TABLE] = "register_table",
	[DDL_UNREGISTER_TABLE] = "unregister_table",
	[DDL_DROP_TABLE] = "drop_table",
	[DDL_CHECK_ENUMS] = "check_enums",
	[DDL_EXEC] = "ddl"
};

typedef enum ChannelField
{
	CHANNEL_VERSION,
	CHANNEL_ORIGIN,
	CHANNEL_EVENT,
	CHANNEL_OPERATION,
	CHANNEL_SCHEMA,
	CHANNEL_TABLE,
	CHANNEL_PUBLICATIONS,
	CHANNEL_SQL,
	CHANNEL_STORED_AT,
	CHANNEL_NFIELDS
} ChannelField;

static const struct
{
	const char *name;
	Oid			type;
}			channel_fields[CHANNEL_NFIELDS] = {
	[CHANNEL_VERSION] = {"protocol_version", INT2OID},
	[CHANNEL_ORIGIN] = {"origin_node", TEXTOID},
	[CHANNEL_EVENT] = {"event_id", UUIDOID},
	[CHANNEL_OPERATION] = {"op_type", TEXTOID},
	[CHANNEL_SCHEMA] = {"schema_name", TEXTOID},
	[CHANNEL_TABLE] = {"table_name", TEXTOID},
	[CHANNEL_PUBLICATIONS] = {"pub_names", TEXTARRAYOID},
	[CHANNEL_SQL] = {"ddl_sql", TEXTOID},
	[CHANNEL_STORED_AT] = {"stored_at", TIMESTAMPTZOID}
};

typedef struct DDLEvent
{
	const char *origin;
	pg_uuid_t  *id;
	DDLOperation op;
	const char *schema;
	const char *table;
	const char *sql;
} DDLEvent;

typedef struct PublicationRoute
{
	Oid			relid;
	List	   *names;
} PublicationRoute;

typedef struct AlterTablePreInfo
{
	TupleDesc	desc;
	List	   *gen_colnames;
	List	   *ident_colnames;
	List	   *connames;
	List	   *unvalidated;
	List	   *implicit_drops;
} AlterTablePreInfo;

/*
 * Each command runs through the next hook exactly once. Preparation may
 * reject it, adjust a private parse tree, or schedule work after success.
 * By default a command passes through with no post-processing.
 */
typedef struct DDLCommand
{
	Oid			channel;
	Oid			registry;
	bool		subscriber;
	Node	   *stmt;
	void		(*after) (struct DDLCommand *cmd);

	/* Names and publications must survive a rename or drop. */
	Oid			relid;
	const char *schema;
	const char *table;
	List	   *pubnames;
	List	   *slots;			/* checked targets, pending the first event */
	bool		explicit_slots;
	const char *subname;		/* index before rename/drop, or comment target */
	AlterTablePreInfo *alter;
	List	   *indexes;
	List	   *prune;
	List	   *inheritance_peers;
	List	   *routes;
	const char *publication;
} DDLCommand;

static bool ddlsync_enabled = true;
static bool ddlsync_require_ready_slot = true;
static bool ddlsync_require_ready_ddl = false;
static char *ddlsync_required_ddl_slots;
static bool ddlsync_allow_subscriber_ddl = false;
static bool ddlsync_internal = false;
static ProcessUtility_hook_type prev_ProcessUtility_hook = NULL;
static object_access_hook_type prev_object_access_hook = NULL;
static DDLCommand *cascade_command = NULL;

/* -------------------------------------------------------------------------
 * Identity & Core Extension Object Lookups
 * -------------------------------------------------------------------------
 */
static Oid
ddlsync_ext_nspoid(void)
{
	if (!IsTransactionState() ||
		!OidIsValid(get_extension_oid("pg_ddlsync", true)))
		return InvalidOid;

	return get_namespace_oid(DDLSYNC_SCHEMA, true);
}

/*
 * A database template copies the installation salt, but the clone gets
 * a new database OID. Physical standbys retain all three components.
 */
static char *
local_origin_node(void)
{
	oidvector  *noargs = buildoidvector(NULL, 0);
	Oid			salt;

	/* As for the registry, ordinary table owners need no schema grants. */
	salt = GetSysCacheOid3(PROCNAMEARGSNSP, Anum_pg_proc_oid,
						   CStringGetDatum("_node_salt"), PointerGetDatum(noargs),
						   ObjectIdGetDatum(ddlsync_ext_nspoid()));
	pfree(noargs);
	if (!OidIsValid(salt))
		elog(ERROR, "pg_ddlsync installation salt is missing");

	return psprintf(UINT64_FORMAT ":%u:%s", GetSystemIdentifier(), MyDatabaseId,
					TextDatumGetCString(OidFunctionCall0(salt)));
}

Datum
ddlsync_local_node_id(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(local_origin_node()));
}

static Oid
ddlsync_channel_oid(void)
{
	Oid			nsp = ddlsync_ext_nspoid();

	return OidIsValid(nsp) ? get_relname_relid(DDLSYNC_CHANNEL, nsp) : InvalidOid;
}

static Oid
ddlsync_registry_oid(void)
{
	Oid			nsp = ddlsync_ext_nspoid();

	return OidIsValid(nsp) ? get_relname_relid(DDLSYNC_REGISTRY, nsp) : InvalidOid;
}

/*
 * Existing FOR ALL TABLES publications predate our utility hook. Add just
 * the two exclusions, leaving their other memberships and options intact.
 * Use the core mapping helper for dependencies and relcache invalidation.
 */
Datum
ddlsync_exclude_internal_tables(PG_FUNCTION_ARGS)
{
	PublicationRelInfo channel = {.except = true};
	PublicationRelInfo registry = {.except = true};
	AlterPublicationStmt *stmt = makeNode(AlterPublicationStmt);
	List	   *pubids;
	Oid			reserved;
	ListCell   *lc;

	if (!creating_extension || !superuser())
		elog(ERROR, "pg_ddlsync installation helper called outside installation");

	channel.relation = table_open(ddlsync_channel_oid(), NoLock);
	registry.relation = table_open(ddlsync_registry_oid(), NoLock);
	stmt->for_all_tables = true;
	pubids = GetAllTablesPublications();
	reserved = get_publication_oid(DDLSYNC_PUBLICATION, true);
	if (OidIsValid(reserved))
		pubids = list_append_unique_oid(pubids, reserved);
	list_sort(pubids, list_oid_cmp);
	foreach(lc, pubids)
	{
		Oid			pubid = lfirst_oid(lc);
		HeapTuple	tup;
		Form_pg_publication pub;

		/* Recheck the publication after locking as ALTER PUBLICATION does. */
		LockDatabaseObject(PublicationRelationId, pubid, 0, AccessExclusiveLock);
		tup = SearchSysCache1(PUBLICATIONOID, ObjectIdGetDatum(pubid));
		if (!HeapTupleIsValid(tup))
			continue;
		pub = (Form_pg_publication) GETSTRUCT(tup);

		/* DROP EXTENSION can leave the empty channel publication behind. */
		if (strcmp(NameStr(pub->pubname), DDLSYNC_PUBLICATION) == 0 &&
			(pub->puballtables || pub->puballsequences ||
			 is_table_publication(pubid) || is_schema_publication(pubid)))
			ereport(ERROR,
					(errcode(ERRCODE_DUPLICATE_OBJECT),
					 errmsg("publication \"%s\" already has members", DDLSYNC_PUBLICATION),
					 errhint("Rename the existing publication before installing pg_ddlsync.")));

		if (pub->puballtables)
		{
			publication_add_relation(pubid, &channel, true, stmt);
			publication_add_relation(pubid, &registry, true, stmt);
		}
		ReleaseSysCache(tup);
	}
	table_close(registry.relation, NoLock);
	table_close(channel.relation, NoLock);
	PG_RETURN_VOID();
}

static void
check_schema_allowed(const char *schema)
{
	if (schema == NULL || schema[0] == '\0' ||
		strcmp(schema, DDLSYNC_SCHEMA) == 0 ||
		strncmp(schema, "pg_", 3) == 0 ||
		strcmp(schema, "information_schema") == 0)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("schema \"%s\" cannot be managed by pg_ddlsync",
						schema ? schema : "")));
}

static List *
relation_all_puboids(Oid relid)
{
	List	   *allpubs;
	List	   *pubs;

	if (!OidIsValid(relid))
		return NIL;

	allpubs = list_difference_oid(GetAllTablesPublications(),
								  GetRelationExcludedPublications(relid));
	pubs = GetRelationIncludedPublications(relid);
	pubs = list_concat_unique_oid(pubs,
								  GetSchemaPublications(get_rel_namespace(relid)));
	return list_concat_unique_oid(pubs, allpubs);
}

static void
check_channel(Relation rel)
{
	TupleDesc	desc = RelationGetDescr(rel);
	int			i;

	if (RelationGetForm(rel)->relkind != RELKIND_RELATION ||
		RelationGetForm(rel)->relpersistence != RELPERSISTENCE_PERMANENT ||
		RelationGetForm(rel)->relam != get_table_am_oid("ddlsync_am", false) ||
		desc->natts != CHANNEL_NFIELDS)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("invalid pg_ddlsync channel definition")));

	if (RelationGetIndexList(rel) != NIL || rel->trigdesc != NULL ||
		RelationGetForm(rel)->relhasrules ||
		RelationGetForm(rel)->relrowsecurity)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("indexes, triggers, rules, and RLS are not supported on ddlsync.ddl_channel")));

	for (i = 0; i < CHANNEL_NFIELDS; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped || att->atttypid != channel_fields[i].type ||
			strcmp(NameStr(att->attname), channel_fields[i].name) != 0)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("invalid pg_ddlsync channel column layout")));
	}
}

static void
check_core_objects(Oid channel, Oid registry)
{
	Relation	chanrel;
	Relation	regrel;
	List	   *pubs;
	Publication *pub;
	List	   *rels;
	HeapTuple	tuple;
	bool		no_filter;
	bool		no_collist;

	if (!OidIsValid(channel) || !OidIsValid(registry))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("pg_ddlsync internal tables are missing")));

	chanrel = table_open(channel, AccessShareLock);
	check_channel(chanrel);
	table_close(chanrel, AccessShareLock);

	regrel = table_open(registry, AccessShareLock);
	if (RelationGetForm(regrel)->relkind != RELKIND_RELATION ||
		RelationGetForm(regrel)->relpersistence != RELPERSISTENCE_PERMANENT ||
		RelationGetForm(regrel)->relam != HEAP_TABLE_AM_OID ||
		regrel->trigdesc != NULL ||
		RelationGetDescr(regrel)->natts != 2 ||
		TupleDescAttr(RelationGetDescr(regrel), 0)->atttypid != REGCLASSOID)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("invalid ddlsync.managed_tables definition")));
	table_close(regrel, AccessShareLock);

	if (relation_all_puboids(registry) != NIL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
				 errmsg("ddlsync.managed_tables must not be published")));

	pubs = relation_all_puboids(channel);
	if (list_length(pubs) != 1)
		goto bad_pub;

	pub = GetPublication(linitial_oid(pubs));
	if (strcmp(pub->name, DDLSYNC_PUBLICATION) != 0 ||
		pub->alltables || pub->allsequences ||
		!pub->pubactions.pubinsert || pub->pubactions.pubupdate ||
		pub->pubactions.pubdelete || pub->pubactions.pubtruncate ||
		GetPublicationSchemas(pub->oid) != NIL)
		goto bad_pub;

	rels = GetIncludedPublicationRelations(pub->oid, PUBLICATION_PART_ROOT);
	if (list_length(rels) != 1 || linitial_oid(rels) != channel)
		goto bad_pub;

	tuple = SearchSysCache2(PUBLICATIONRELMAP,
							ObjectIdGetDatum(channel),
							ObjectIdGetDatum(pub->oid));
	if (!HeapTupleIsValid(tuple))
		goto bad_pub;
	(void) SysCacheGetAttr(PUBLICATIONRELMAP, tuple,
						   Anum_pg_publication_rel_prqual, &no_filter);
	(void) SysCacheGetAttr(PUBLICATIONRELMAP, tuple,
						   Anum_pg_publication_rel_prattrs, &no_collist);
	ReleaseSysCache(tuple);
	if (no_filter && no_collist)
		return;

bad_pub:
	ereport(ERROR,
			(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
			 errmsg("invalid pg_ddlsync channel publication"),
			 errhint("Keep ddlsync.ddl_channel published exclusively in p_ddl with publish = 'insert' and no filters or column list.")));
}

/* -------------------------------------------------------------------------
 * Registry (ddlsync.managed_tables) & Subscription Helpers
 * -------------------------------------------------------------------------
 */
static List *
read_managed_relids(Oid registry)
{
	Relation	rel;
	Snapshot	snap;
	TableScanDesc scan;
	TupleTableSlot *slot;
	List	   *relids = NIL;

	rel = table_open(registry, AccessShareLock);
	/* A registration may have committed while we waited for the table lock. */
	snap = RegisterSnapshot(GetLatestSnapshot());
	scan = table_beginscan(rel, snap, 0, NULL, SO_NONE);
	slot = table_slot_create(rel, NULL);

	while (table_scan_getnextslot(scan, ForwardScanDirection, slot))
	{
		bool		isnull;
		Datum		d = slot_getattr(slot, 1, &isnull);

		if (!isnull)
			relids = lappend_oid(relids, DatumGetObjectId(d));
	}

	ExecDropSingleTupleTableSlot(slot);
	table_endscan(scan);
	UnregisterSnapshot(snap);
	table_close(rel, AccessShareLock);

	return relids;
}

/*
 * The target table lock serializes membership changes. Look up just its
 * registry row using a fresh snapshot after any wait. A DROP authorized by
 * core can remove that row without giving the caller registry DML rights.
 */
static bool
registry_lookup(Oid registry, Oid relid, bool remove)
{
	LOCKMODE	mode = remove ? RowExclusiveLock : AccessShareLock;
	Relation	rel;
	Oid			indexid;
	ScanKeyData key;
	SysScanDesc scan;
	Snapshot	snap;
	HeapTuple	tuple;
	bool		found;

	if (!OidIsValid(registry) || !OidIsValid(relid))
		return false;

	rel = table_open(registry, mode);
	indexid = RelationGetPrimaryKeyIndex(rel, false);
	ScanKeyInit(&key, 1, BTEqualStrategyNumber, F_OIDEQ, ObjectIdGetDatum(relid));
	snap = RegisterSnapshot(GetLatestSnapshot());
	scan = systable_beginscan(rel, indexid, OidIsValid(indexid), snap, 1, &key);
	tuple = systable_getnext(scan);
	found = HeapTupleIsValid(tuple);
	if (found && remove)
		simple_table_tuple_delete(rel, &tuple->t_self, snap);
	systable_endscan(scan);
	UnregisterSnapshot(snap);
	table_close(rel, remove ? NoLock : mode);
	if (found && remove)
		CommandCounterIncrement();
	return found;
}

static bool
is_managed_relid(Oid registry, Oid relid)
{
	return registry_lookup(registry, relid, false);
}

static void
registry_remove_relid(Oid relid)
{
	(void) registry_lookup(ddlsync_registry_oid(), relid, true);
}

static bool
relation_is_empty(Relation rel)
{
	Snapshot	snap = RegisterSnapshot(GetLatestSnapshot());
	TableScanDesc scan = table_beginscan(rel, snap, 0, NULL, SO_NONE);
	TupleTableSlot *slot = table_slot_create(rel, NULL);
	bool		has_row = table_scan_getnextslot(scan, ForwardScanDirection, slot);

	ExecDropSingleTupleTableSlot(slot);
	table_endscan(scan);
	UnregisterSnapshot(snap);
	return !has_row;
}

static void
registry_add_relid(Oid relid)
{
	Oid			argtypes[1] = {REGCLASSOID};
	Datum		values[1] = {ObjectIdGetDatum(relid)};
	bool		prev = ddlsync_internal;

	ddlsync_internal = true;
	PG_TRY();
	{
		SPIPlanPtr	plan;

		if (SPI_connect() != SPI_OK_CONNECT)
			elog(ERROR, "pg_ddlsync: SPI_connect failed");
		plan = SPI_prepare("INSERT INTO ddlsync.managed_tables (relid) "
						   "VALUES ($1) ON CONFLICT (relid) DO NOTHING",
						   1, argtypes);
		if (plan == NULL)
			elog(ERROR, "pg_ddlsync: could not prepare registry SQL");
		if (SPI_execute_snapshot(plan, values, NULL, GetLatestSnapshot(),
								 InvalidSnapshot, false, true, 0) < 0)
			elog(ERROR, "pg_ddlsync: internal registry SQL failed");
		SPI_finish();
	}
	PG_FINALLY();
	{
		ddlsync_internal = prev;
	}
	PG_END_TRY();
	CommandCounterIncrement();
}

/*
 * Return OID of the local incoming subscription that subscribes to p_ddl,
 * or InvalidOid if this database is not a subscriber.
 */
static Oid
find_incoming_ddlsync_sub(Oid ignore_subid)
{
	Relation	rel;
	SysScanDesc scan;
	ScanKeyData key;
	HeapTuple	tuple;
	Oid			found_oid = InvalidOid;

	rel = table_open(SubscriptionRelationId, AccessShareLock);
	ScanKeyInit(&key, Anum_pg_subscription_subdbid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(MyDatabaseId));
	scan = systable_beginscan(rel, SubscriptionNameIndexId, true, NULL, 1, &key);

	while (HeapTupleIsValid(tuple = systable_getnext(scan)))
	{
		Form_pg_subscription form = (Form_pg_subscription) GETSTRUCT(tuple);
		Subscription *sub;
		ListCell   *lc;

		if (form->oid == ignore_subid)
			continue;

		sub = GetSubscription(form->oid, true);
		if (sub == NULL)
			continue;

		foreach(lc, sub->publications)
		{
			if (strcmp(strVal(lfirst(lc)), DDLSYNC_PUBLICATION) == 0)
			{
				found_oid = form->oid;
				break;
			}
		}
		MemoryContextDelete(sub->cxt);
		if (OidIsValid(found_oid))
			break;
	}

	systable_endscan(scan);
	table_close(rel, AccessShareLock);
	return found_oid;
}

/* -------------------------------------------------------------------------
 * Business Table Validation & Canonical SQL Synthesis
 * -------------------------------------------------------------------------
 */
static SysScanDesc
begin_column_dependencies(Oid relid, AttrNumber attnum)
{
	Relation	depRel;
	ScanKeyData key[3];

	depRel = table_open(DependRelationId, AccessShareLock);
	ScanKeyInit(&key[0], Anum_pg_depend_refclassid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(RelationRelationId));
	ScanKeyInit(&key[1], Anum_pg_depend_refobjid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	ScanKeyInit(&key[2], Anum_pg_depend_refobjsubid, BTEqualStrategyNumber,
				F_INT4EQ, Int32GetDatum(attnum));

	return systable_beginscan(depRel, DependReferenceIndexId, true, NULL, 3, key);
}

static void
end_catalog_scan(SysScanDesc scan)
{
	Relation	catalog = scan->heap_rel;

	systable_endscan(scan);
	table_close(catalog, AccessShareLock);
}

static bool
has_owned_sequence(Oid relid, AttrNumber attnum)
{
	SysScanDesc scan = begin_column_dependencies(relid, attnum);
	HeapTuple	tup;
	bool		found = false;

	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_depend dep = (Form_pg_depend) GETSTRUCT(tup);

		if (dep->classid == RelationRelationId &&
			dep->objsubid == 0 &&
			(dep->deptype == DEPENDENCY_AUTO ||
			 dep->deptype == DEPENDENCY_INTERNAL) &&
			get_rel_relkind(dep->objid) == RELKIND_SEQUENCE)
		{
			found = true;
			break;
		}
	}
	end_catalog_scan(scan);
	return found;
}

static int
push_ddlsync_search_path(void)
{
	int			nestlevel = NewGUCNestLevel();

	(void) set_config_option("search_path", DDLSYNC_SEARCH_PATH,
							 PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_SAVE, true, 0, false);
	if (quote_all_identifiers)
		(void) set_config_option("quote_all_identifiers", "off",
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);
	return nestlevel;
}

/*
 * ruleutils prints typed constants using the session's output functions.
 * Use fixed formats for both DDL deparsing and replay. The caller restores
 * all settings at this GUC nest level before processing ordinary row data.
 */
static int
push_ddlsync_sql_settings(void)
{
	int			nestlevel = push_ddlsync_search_path();

	if (DateStyle != USE_ISO_DATES || DateOrder != DATEORDER_YMD)
		(void) set_config_option("DateStyle", "ISO, YMD",
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);
	if (IntervalStyle != INTSTYLE_POSTGRES)
		(void) set_config_option("IntervalStyle", "postgres",
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);
	if (extra_float_digits < 3)
		(void) set_config_option("extra_float_digits", "3",
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);
	/* For money constants a decimal comma can look like a grouping mark. */
	if (strcmp(locale_monetary, "C") != 0)
		(void) set_config_option("lc_monetary", "C",
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);
	return nestlevel;
}

/*
 * Use the same type spelling for registration checks, CREATE TABLE and ALTER.
 * COLLATE "default" can override a domain's own non-default collation.
 */
static char *
format_column_type(Form_pg_attribute att)
{
	int			nestlevel;
	char	   *res = NULL;

	/*
	 * format_type emits exactly one [] for a regular array. LIKE and
	 * CREATE TABLE AS can record zero dimensions. Plain storage types
	 * such as oidvector are printed by name and need no such restriction.
	 */
	if (att->attndims != 1 && type_is_array(att->atttypid) &&
		TypeIsToastable(att->atttypid))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("table \"%s\" has an unsupported array declaration for column \"%s\"",
						get_rel_name(att->attrelid), NameStr(att->attname)),
				 errdetail("The column has %d declared dimensions, but replay would declare one.", att->attndims),
				 errhint("Declare a single array dimension. PostgreSQL still accepts multidimensional values.")));

	nestlevel = push_ddlsync_search_path();
	PG_TRY();
	{
		res = format_type_with_typemod(att->atttypid, att->atttypmod);
		if (OidIsValid(att->attcollation) &&
			att->attcollation != get_typcollation(att->atttypid))
			res = psprintf("%s COLLATE %s", res,
						   generate_collation_name(att->attcollation));
	}
	PG_FINALLY();
	{
		AtEOXact_GUC(false, nestlevel);
	}
	PG_END_TRY();
	return res;
}

static char *
deparse_catalog_expr(Node *expr, Relation rel)
{
	int			nestlevel = push_ddlsync_sql_settings();
	char	   *res = NULL;

	PG_TRY();
	{
		List	   *dpctx = (rel != NULL)
			? deparse_context_for(RelationGetRelationName(rel), RelationGetRelid(rel))
			: NIL;

		/* Generated expressions are compared as SQL, including literals. */
		if (rel != NULL)
		{
			(void) set_config_option("TimeZone", "UTC", PGC_USERSET, PGC_S_SESSION,
									 GUC_ACTION_SAVE, true, 0, false);
			if (bytea_output != BYTEA_OUTPUT_HEX)
				(void) set_config_option("bytea_output", "hex", PGC_USERSET, PGC_S_SESSION,
										 GUC_ACTION_SAVE, true, 0, false);
		}
		res = deparse_expression(expr, dpctx, false, false);
	}
	PG_FINALLY();
	{
		AtEOXact_GUC(false, nestlevel);
	}
	PG_END_TRY();
	return res;
}

static char *
deparse_constraintdef_safe(Oid conoid)
{
	int			nestlevel = push_ddlsync_sql_settings();
	char	   *condef = NULL;

	PG_TRY();
	{
		condef = TextDatumGetCString(DirectFunctionCall1(pg_get_constraintdef,
														 ObjectIdGetDatum(conoid)));
	}
	PG_FINALLY();
	{
		AtEOXact_GUC(false, nestlevel);
	}
	PG_END_TRY();
	return condef;
}

static char *
deparse_indexdef_safe(Oid idxoid)
{
	int			nestlevel = push_ddlsync_sql_settings();
	char	   *idxdef = NULL;

	PG_TRY();
	{
		idxdef = pg_get_indexdef_string(idxoid);
	}
	PG_FINALLY();
	{
		AtEOXact_GUC(false, nestlevel);
	}
	PG_END_TRY();
	return idxdef;
}

static char *
build_replica_identity_sql(Relation rel, const char *schema, const char *table)
{
	char		ri = RelationGetForm(rel)->relreplident;

	switch (ri)
	{
		case REPLICA_IDENTITY_DEFAULT:
			return psprintf("ALTER TABLE ONLY %s.%s REPLICA IDENTITY DEFAULT",
							quote_identifier(schema), quote_identifier(table));
		case REPLICA_IDENTITY_FULL:
			return psprintf("ALTER TABLE ONLY %s.%s REPLICA IDENTITY FULL",
							quote_identifier(schema), quote_identifier(table));
		case REPLICA_IDENTITY_NOTHING:
			return psprintf("ALTER TABLE ONLY %s.%s REPLICA IDENTITY NOTHING",
							quote_identifier(schema), quote_identifier(table));
		case REPLICA_IDENTITY_INDEX:
			{
				Oid			idxoid = RelationGetReplicaIndex(rel);

				if (!OidIsValid(idxoid))
					ereport(ERROR,
							(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
							 errmsg("missing replica identity index on table \"%s.%s\"",
									schema, table)));
				return psprintf("ALTER TABLE ONLY %s.%s REPLICA IDENTITY USING INDEX %s",
								quote_identifier(schema),
								quote_identifier(table),
								quote_identifier(get_rel_name(idxoid)));
			}
		default:
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("unsupported replica identity mode '%c'", ri)));
	}
	return NULL;
}

/* Built-in reg* types have an implicit binary cast to oid. */
static bool
is_oid_alias(Oid type)
{
	type = getBaseType(type);
	return type != INT4OID && type != OIDOID && IsBinaryCoercible(type, OIDOID);
}

/* ruleutils prints implicit reference casts explicitly on replay. */
static Node *
reference_input(Node *node)
{
	/* Also expose numbers coerced to the list's common reg* type. */
	while (IsA(node, RelabelType))
		node = (Node *) castNode(RelabelType, node)->arg;
	if (IsA(node, ArrayCoerceExpr) && exprType(node) == OIDARRAYOID)
		return (Node *) castNode(ArrayCoerceExpr, node)->arg;
	return node;
}

static bool
is_reference_array(Oid type)
{
	Oid			element = get_base_element_type(type);

	return OidIsValid(element) && is_oid_alias(element);
}

/* Both operators and direct function calls can order array elements. */
static bool
orders_reference_array(Oid fn, List *args)
{
	switch (fn)
	{
		case F_ARRAY_LT:
		case F_ARRAY_LE:
		case F_ARRAY_GT:
		case F_ARRAY_GE:
		case F_BTARRAYCMP:
		case F_ARRAY_LARGER:
		case F_ARRAY_SMALLER:
		case F_ARRAY_SORT_ANYARRAY:
		case F_ARRAY_SORT_ANYARRAY_BOOL:
		case F_ARRAY_SORT_ANYARRAY_BOOL_BOOL:
			return is_reference_array(exprType(linitial(args)));
		default:
			return false;
	}
}

/*
 * Logical apply does not supply tableoid while computing stored columns.
 * OID aliases resolve by name on each node. Their numeric values and order
 * can differ even when the references themselves compare equal.
 */
static bool
contains_local_oid(Node *node, void *context)
{
	Node	   *arg = NULL;
	List	   *args = NIL;
	Oid			fn = InvalidOid;

	if (node == NULL)
		return false;
	if (IsA(node, Var))
		return castNode(Var, node)->varattno == TableOidAttributeNumber;
	if (IsA(node, MinMaxExpr) &&
		(is_oid_alias(exprType(node)) || is_reference_array(exprType(node))))
		return true;

	/* NULLIF returns oid. Only a direct null test discards that value. */
	if (IsA(node, NullTest) && IsA(castNode(NullTest, node)->arg, NullIfExpr))
	{
		NullIfExpr *op = castNode(NullIfExpr, castNode(NullTest, node)->arg);

		fn = op->opfuncid;
		args = op->args;
	}
	else if (IsA(node, OpExpr) || IsA(node, DistinctExpr))
	{
		OpExpr    *op = (OpExpr *) node;

		fn = op->opfuncid;
		args = op->args;
	}
	else if (IsA(node, ScalarArrayOpExpr))
	{
		ScalarArrayOpExpr *op = castNode(ScalarArrayOpExpr, node);

		fn = op->opfuncid;
		args = op->args;
	}
	else if (IsA(node, CoerceToDomain) || IsA(node, RelabelType))
	{
		Oid			base = getBaseType(exprType(node));

		if (base == INT4OID || base == OIDOID)
			arg = IsA(node, CoerceToDomain)
				? (Node *) castNode(CoerceToDomain, node)->arg
				: (Node *) castNode(RelabelType, node)->arg;
	}
	else if (IsA(node, FuncExpr))
	{
		FuncExpr   *func = castNode(FuncExpr, node);

		fn = func->funcid;
		args = func->args;
		if (fn == F_INT8_OID)
			arg = linitial(args);
	}

	if (orders_reference_array(fn, args))
		return true;
	if (fn == F_OIDEQ || fn == F_OIDNE)
	{
		bool		array = IsA(node, ScalarArrayOpExpr);
		Node	   *left = reference_input(linitial(args));
		Node	   *right = reference_input(lsecond(args));
		Oid			type = exprType(left);

		if (is_oid_alias(type))
		{
			if (array && IsA(right, ArrayExpr))
			{
				/* Reparsed oid[] literals can carry the cast on each element. */
				ListCell   *lc;

				foreach(lc, castNode(ArrayExpr, right)->elements)
				{
					Node	   *elem = reference_input(lfirst(lc));

					if (exprType(elem) != type || contains_local_oid(elem, context))
						return true;
				}
				/*
				 * ruleutils prints the array cast, but reparsing pushes it
				 * down to each element. Omit that redundant cast in the
				 * private tree used for the generated expression signature.
				 */
				if (context && *((bool *) context))
					lsecond(args) = right;
				return contains_local_oid(left, context);
			}
			if (type == (array ? get_base_element_type(exprType(right)) : exprType(right)))
				return contains_local_oid(left, context) || contains_local_oid(right, context);
		}
	}

	if (arg && is_oid_alias(exprType(arg)))
		return true;
	return expression_tree_walker(node, contains_local_oid, context);
}

/* Use the catalog tree before planning can fold a regclass cast to a number. */
static bool
catalog_expr_has_local_oid(SysCacheIdentifier cache, HeapTuple tup, AttrNumber attnum)
{
	bool		isnull;
	Datum		value = SysCacheGetAttr(cache, tup, attnum, &isnull);

	return !isnull && contains_local_oid(stringToNode(TextDatumGetCString(value)), NULL);
}

static void
check_constraint_expression(HeapTuple tup)
{
	Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(tup);

	if (con->contype == CONSTRAINT_CHECK && con->conenforced &&
		catalog_expr_has_local_oid(CONSTROID, tup, Anum_pg_constraint_conbin))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("check constraint \"%s\" depends on a node-local OID",
						NameStr(con->conname)),
				 errhint("Use a stable key or compare object references for equality.")));
}

/* Return whether this index has expressions whose enum order matters. */
static bool
check_published_index(Oid idxoid, const char *schema, const char *table)
{
	HeapTuple	tup = SearchSysCache1(INDEXRELID, ObjectIdGetDatum(idxoid));

	if (!HeapTupleIsValid(tup))
		elog(ERROR, "cache lookup failed for index %u", idxoid);
	/* Bootstrap would turn an invalid index into a valid one on replay. */
	if (!((Form_pg_index) GETSTRUCT(tup))->indisvalid)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("invalid index \"%s\" on table \"%s.%s\"",
						get_rel_name(idxoid), schema, table),
				 errhint("Rebuild or drop the index before registering or refreshing the table.")));
	if (heap_attisnull(tup, Anum_pg_index_indexprs, NULL) &&
		heap_attisnull(tup, Anum_pg_index_indpred, NULL))
	{
		ReleaseSysCache(tup);
		return false;
	}
	if (catalog_expr_has_local_oid(INDEXRELID, tup, Anum_pg_index_indexprs) ||
		catalog_expr_has_local_oid(INDEXRELID, tup, Anum_pg_index_indpred))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("index \"%s\" on table \"%s.%s\" depends on a node-local OID",
						get_rel_name(idxoid), schema, table),
				 errhint("Use a stable key or compare object references for equality.")));
	ReleaseSysCache(tup);
	return true;
}

static void
check_local_oid(Relation rel, Form_pg_attribute att, Node *expr, bool deparse)
{
	if (contains_local_oid(expr, &deparse) &&
		(att->attgenerated == ATTRIBUTE_GENERATED_STORED || !relation_is_empty(rel)))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("pg_ddlsync cannot compute column \"%s\" from a node-local OID",
						NameStr(att->attname)),
				 errhint("Use a stable key instead of tableoid or the numeric value of an object reference.")));
}

static void
check_index_reference(List *pending, Oid indexid)
{
	if (list_member_oid(pending, indexid))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("column expression references index \"%s\" before it is available on the subscriber",
						get_rel_name(indexid)),
				 errhint("Define the expression in a separate ALTER TABLE after the index is in place.")));
}

/*
 * Check the expression actually deparsed before these indexes are ready.
 * pg_depend omits array elements, and a temporary domain default does not
 * have a pg_attrdef row for the new column.
 */
static bool
check_early_index_refs(Node *node, void *context)
{
	List	   *pending = context;

	if (!node || !pending)
		return false;
	if (IsA(node, Const))
	{
		Const	   *c = castNode(Const, node);
		Oid			type;
		Oid			element;

		if (c->constisnull)
			return false;
		type = getBaseType(c->consttype);
		element = get_element_type(type);
		if (type == REGCLASSOID)
			check_index_reference(pending, DatumGetObjectId(c->constvalue));
		else if (OidIsValid(element) && getBaseType(element) == REGCLASSOID)
		{
			ArrayIterator iter = array_create_iterator(DatumGetArrayTypeP(c->constvalue), 0, NULL);
			Datum		value;
			bool		isnull;

			while (array_iterate(iter, &value, &isnull))
				if (!isnull)
					check_index_reference(pending, DatumGetObjectId(value));
			array_free_iterator(iter);
		}
		return false;
	}
	return expression_tree_walker(node, check_early_index_refs, context);
}

/* Resolve local OIDs to SQL names before comparing expressions across nodes. */
static char *
generation_expression(Relation rel, AttrNumber attnum, List *pending_indexes)
{
	Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel), attnum - 1);
	Node	   *expr = TupleDescGetDefault(RelationGetDescr(rel), attnum);

	if (expr == NULL)
		elog(ERROR, "missing generation expression for attribute %d", attnum);
	if (att->attgenerated == ATTRIBUTE_GENERATED_STORED)
		check_local_oid(rel, att, expr, true);
	check_early_index_refs(expr, pending_indexes);
	return deparse_catalog_expr(expr, rel);
}

static DefElem *
find_defelem(List *options, const char *name)
{
	ListCell   *lc;

	foreach(lc, options)
	{
		DefElem    *d = lfirst_node(DefElem, lc);

		if (strcmp(d->defname, name) == 0)
			return d;
	}
	return NULL;
}

/* Serialize definitions only.  sequence_options() omits the live counter. */
static void
append_sequence_options(StringInfo buf, Oid seqid, List *changes)
{
	foreach_node(DefElem, opt, sequence_options(seqid))
	{
		if (changes != NIL && !find_defelem(changes, opt->defname))
			continue;
		appendStringInfoString(buf, changes == NIL ? " " : " SET ");
		if (strcmp(opt->defname, "cycle") == 0)
			appendStringInfoString(buf, defGetBoolean(opt) ? "CYCLE" : "NO CYCLE");
		else
			appendStringInfo(buf, "%s " INT64_FORMAT,
							 asc_toupper(opt->defname, strlen(opt->defname)),
							 defGetInt64(opt));
	}
}

static void
append_identity_clause(StringInfo buf, Relation rel, Form_pg_attribute att,
					   List *changes)
{
	const char *mode = att->attidentity == ATTRIBUTE_IDENTITY_ALWAYS ? "ALWAYS" : "BY DEFAULT";
	Oid			seqid;

	if (changes != NIL && find_defelem(changes, "generated"))
	{
		appendStringInfo(buf, " SET GENERATED %s", mode);
		if (list_length(changes) == 1)
			return;
	}

	seqid = getIdentitySequence(rel, att->attnum, false);
	if (changes == NIL)
		appendStringInfo(buf, " GENERATED %s AS IDENTITY (SEQUENCE NAME %s", mode,
						 quote_qualified_identifier(get_namespace_name(RelationGetNamespace(rel)),
													get_rel_name(seqid)));
	append_sequence_options(buf, seqid, changes);
	if (changes == NIL)
		appendStringInfoChar(buf, ')');
}

static char *
format_default_change(const char *schema, const char *table,
					  const char *column, Node *expr)
{
	return psprintf("ALTER TABLE ONLY %s.%s ALTER COLUMN %s %s",
					quote_identifier(schema), quote_identifier(table),
					quote_identifier(column),
					expr ? psprintf("SET DEFAULT %s", deparse_catalog_expr(expr, NULL))
					: "DROP DEFAULT");
}

static void
format_column_def(Relation rel, Form_pg_attribute att, StringInfo buf,
				  List *pending_indexes)
{
	appendStringInfo(buf, "%s %s",
					 quote_identifier(NameStr(att->attname)),
					 format_column_type(att));

	if (att->attidentity != '\0')
		append_identity_clause(buf, rel, att, NIL);
	else if (att->attgenerated != '\0')
		appendStringInfo(buf, " GENERATED ALWAYS AS (%s) %s",
						 generation_expression(rel, att->attnum, pending_indexes),
						 att->attgenerated == ATTRIBUTE_GENERATED_STORED ? "STORED" : "VIRTUAL");
	else if (att->atthasdef)
	{
		Node	   *expr = TupleDescGetDefault(RelationGetDescr(rel), att->attnum);

		check_early_index_refs(expr, pending_indexes);
		appendStringInfo(buf, " DEFAULT %s", deparse_catalog_expr(expr, NULL));
	}
}

/*
 * Traverse live columns in declaration order, including arrays of domains
 * and composite fields. Use a work list so repeated types are visited once.
 */
static List *
queue_column_types(List *types, TupleDesc desc)
{
	for (int i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (!att->attisdropped)
			types = list_append_unique_oid(types, att->atttypid);
	}
	return types;
}

/* Follow direct types and function or operator results in pg_depend. */
static List *
queue_expression_types(List *types, Oid classid, Oid objid)
{
	Relation	deps = table_open(DependRelationId, AccessShareLock);
	ScanKeyData key[2];
	SysScanDesc scan;
	HeapTuple	tup;

	ScanKeyInit(&key[0], Anum_pg_depend_classid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(classid));
	ScanKeyInit(&key[1], Anum_pg_depend_objid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(objid));
	scan = systable_beginscan(deps, DependDependerIndexId, true, NULL, 2, key);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_depend dep = (Form_pg_depend) GETSTRUCT(tup);

		if (dep->refclassid == TypeRelationId)
			types = list_append_unique_oid(types, dep->refobjid);
		else if (dep->refclassid == ProcedureRelationId)
			types = list_append_unique_oid(types, get_func_rettype(dep->refobjid));
		else if (dep->refclassid == OperatorRelationId)
			types = list_append_unique_oid(types, get_op_rettype(dep->refobjid));
	}
	end_catalog_scan(scan);
	return types;
}

typedef struct EnumType
{
	Oid			oid;
	char	   *name;
	char	   *sortkey;
} EnumType;

static int
compare_enum_types(const ListCell *a, const ListCell *b)
{
	return strcmp(((EnumType *) lfirst(a))->sortkey,
				  ((EnumType *) lfirst(b))->sortkey);
}

static List *
queue_domain_checks(List *types, Oid domain)
{
	Relation	catalog = table_open(ConstraintRelationId, AccessShareLock);
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	row;

	ScanKeyInit(&key, Anum_pg_constraint_contypid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(domain));
	scan = systable_beginscan(catalog, ConstraintTypidIndexId, true, NULL, 1, &key);
	while (HeapTupleIsValid(row = systable_getnext(scan)))
	{
		Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(row);

		check_constraint_expression(row);
		if (con->contype == CONSTRAINT_CHECK)
			types = queue_expression_types(types, ConstraintRelationId, con->oid);
	}
	end_catalog_scan(scan);
	return types;
}

/*
 * Expand only new roots, retaining the visited types across both passes.
 * With no output list, check local domain rules without building a signature.
 */
static List *
expand_type_dependencies(List *types, int start, List **enums)
{
	for (int i = start; i < list_length(types); i++)
	{
		Oid			oid = list_nth_oid(types, i);
		HeapTuple	tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(oid));
		Form_pg_type type;

		if (!HeapTupleIsValid(tup))
			elog(ERROR, "cache lookup failed for type %u", oid);
		type = (Form_pg_type) GETSTRUCT(tup);
		if (type->typtype == TYPTYPE_DOMAIN)
		{
			types = list_append_unique_oid(types, type->typbasetype);
			/* Domain defaults belong to pg_type, but each CHECK owns its dependencies. */
			if (!heap_attisnull(tup, Anum_pg_type_typdefaultbin, NULL))
				types = queue_expression_types(types, TypeRelationId, oid);
			types = queue_domain_checks(types, oid);
		}
		else if (IsTrueArrayType(type))
			types = list_append_unique_oid(types, type->typelem);
		else if (type->typtype == TYPTYPE_RANGE)
			types = list_append_unique_oid(types, get_range_subtype(oid));
		else if (type->typtype == TYPTYPE_MULTIRANGE)
			types = list_append_unique_oid(types, get_multirange_range(oid));
		else if (type->typtype == TYPTYPE_COMPOSITE)
		{
			TupleDesc	fields = lookup_rowtype_tupdesc(oid, -1);

			types = queue_column_types(types, fields);
			ReleaseTupleDesc(fields);
		}
		else if (enums && type->typtype == TYPTYPE_ENUM)
		{
			const char *schema = get_namespace_name(type->typnamespace);
			const char *name = NameStr(type->typname);
			EnumType   *item = palloc_object(EnumType);

			item->oid = oid;
			/* A local check or index cannot supply a missing column dependency. */
			item->name = psprintf("%c%d:%s%d:%s", start ? 'R' : 'E',
								  pg_mbstrlen(schema), schema, pg_mbstrlen(name), name);
			item->sortkey = pg_server_to_any(item->name, strlen(item->name), PG_UTF8);
			*enums = lappend(*enums, item);
		}
		ReleaseSysCache(tup);
	}
	return types;
}

/* Keep the type traversal in sync with tools/schema.sql. */
static List *
table_enums(Relation rel)
{
	TupleDesc	desc = RelationGetDescr(rel);
	List	   *types = queue_column_types(NIL, desc);
	List	   *enums = NIL;
	int			ncolumn_types;

	/* A boolean result can depend on enums absent from the column layout. */
	if (desc->constr)
	{
		for (int i = 0; i < desc->constr->num_defval; i++)
		{
			AttrNumber	attnum = desc->constr->defval[i].adnum;
			Oid			def = GetAttrDefaultOid(RelationGetRelid(rel), attnum);

			types = queue_expression_types(types, AttrDefaultRelationId, def);
		}
	}

	/*
	 * Column dependencies must match exactly. Checks and indexes on an existing
	 * subscriber may introduce extra enums of their own. Visit these last
	 * so a shared type always keeps its column dependency.
	 */
	types = expand_type_dependencies(types, 0, &enums);
	ncolumn_types = list_length(types);

	if (desc->constr)
	{
		for (int i = 0; i < desc->constr->num_check; i++)
		{
			const char *name = desc->constr->check[i].ccname;
			Oid			con = get_relation_constraint_oid(RelationGetRelid(rel), name, false);

			types = queue_expression_types(types, ConstraintRelationId, con);
		}
	}
	foreach_oid(idxoid, RelationGetIndexList(rel))
		types = queue_expression_types(types, RelationRelationId, idxoid);
	types = expand_type_dependencies(types, ncolumn_types, &enums);
	list_free(types);

	/* pg_depend scan order, local OIDs and server encodings can all differ. */
	list_sort(enums, compare_enum_types);
	return enums;
}

/* Use the same signature at registration and after changes to expressions. */
static void
append_enum_signature(StringInfo sig, Relation rel, const char *expected)
{
	int			start = sig->len;
	int			expected_len = expected ? strlen(expected) : 0;
	List	   *enums = table_enums(rel);

	if (enums)
	{
		Relation	catalog = table_open(EnumRelationId, AccessShareLock);
		Relation	idx = index_open(EnumTypIdSortOrderIndexId, AccessShareLock);

		foreach_ptr(EnumType, item, enums)
		{
			ScanKeyData key;
			SysScanDesc scan;
			HeapTuple	row;
			int			offset = sig->len - start;

			/*
			 * Skip subscriber-only dependencies. The next length-prefixed name in
			 * the sorted publisher signature must still match in full.
			 */
			if (expected && item->name[0] == 'R' &&
				(offset >= expected_len ||
				 strncmp(expected + offset, item->name, strlen(item->name)) != 0))
				continue;
			appendStringInfoString(sig, item->name);
			ScanKeyInit(&key, Anum_pg_enum_enumtypid, BTEqualStrategyNumber,
						F_OIDEQ, ObjectIdGetDatum(item->oid));
			scan = systable_beginscan_ordered(catalog, idx, NULL, 1, &key);
			while (HeapTupleIsValid(row = systable_getnext_ordered(scan, ForwardScanDirection)))
			{
				const char *label = NameStr(((Form_pg_enum) GETSTRUCT(row))->enumlabel);

				appendStringInfo(sig, "%d:%s", pg_mbstrlen(label), label);
			}
			systable_endscan_ordered(scan);
		}
		index_close(idx, AccessShareLock);
		table_close(catalog, AccessShareLock);
	}

	if (expected && strcmp(expected, sig->data + start) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("subscriber table \"%s.%s\" enum definitions do not match publisher",
						get_namespace_name(RelationGetNamespace(rel)),
						RelationGetRelationName(rel)),
				 errhint("Compare enum labels and their order in columns, defaults, generated expressions, checks and indexes.")));
}

/*
 * The signature starts with the column layout. Append generated expressions
 * in live column order, length-prefixed because SQL may contain delimiters.
 * During replay compare each field as we build it to identify the first
 * differing formula. The local lengths suffice for each comparison.
 */
static char *
build_column_signature(Relation rel, const char *expected)
{
	TupleDesc	desc = RelationGetDescr(rel);
	StringInfoData sig;
	int			i;

	initStringInfo(&sig);
	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped)
			continue;
		appendStringInfo(&sig, "%s:%s:%d:%c;",
						 NameStr(att->attname),
						 format_column_type(att),
						 att->attnotnull ? 1 : 0,
						 att->attgenerated ? att->attgenerated : '-');
	}

	if (expected && strncmp(expected, sig.data, sig.len) != 0)
		goto layout_mismatch;

	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);
		int			start = sig.len;
		char	   *expr;

		if (att->attisdropped || att->attgenerated == '\0')
			continue;
		expr = generation_expression(rel, att->attnum, NIL);
		appendStringInfo(&sig, "%d:%s", pg_mbstrlen(expr), expr);
		if (expected && strncmp(expected + start, sig.data + start, sig.len - start) != 0)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("subscriber table \"%s.%s\" generated expression for column \"%s\" does not match publisher",
							get_namespace_name(RelationGetNamespace(rel)),
							RelationGetRelationName(rel), NameStr(att->attname)),
					 errhint("Match the subscriber expression to the publisher and retry the registration transaction.")));
	}

	/* Identical generated SQL can depend on different enum sort orders. */
	append_enum_signature(&sig, rel, expected ? expected + sig.len : NULL);
	return sig.data;

layout_mismatch:
	ereport(ERROR,
			(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
			 errmsg("subscriber table \"%s.%s\" column layout does not match publisher",
					get_namespace_name(RelationGetNamespace(rel)),
					RelationGetRelationName(rel)),
			 errhint("Compare column names, types, collations, nullability and generation modes before retrying.")));
}

static SysScanDesc
begin_constraint_scan(Oid relid)
{
	Relation	catalog = table_open(ConstraintRelationId, AccessShareLock);
	ScanKeyData key;

	ScanKeyInit(&key, Anum_pg_constraint_conrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	return systable_beginscan(catalog, ConstraintRelidTypidNameIndexId, true,
							  NULL, 1, &key);
}

static char *
format_add_constraint(const char *schema, const char *table, Form_pg_constraint con)
{
	return psprintf("ALTER TABLE ONLY %s.%s ADD CONSTRAINT %s %s",
					quote_identifier(schema),
					quote_identifier(table),
					quote_identifier(NameStr(con->conname)),
					deparse_constraintdef_safe(con->oid));
}

/*
 * A serial column can lose its default or refer to a renamed sequence.
 * Create the sequence before the table so the actual default resolves, then
 * attach it after CREATE TABLE.  Identity creates its own internal sequence.
 */
static void
append_owned_sequences(Oid relid, const char *schema, const char *table,
					   StringInfo ddl, StringInfo post)
{
	foreach_oid(seqid, getOwnedSequences(relid))
	{
		Oid			owner;
		int32		attnum;
		HeapTuple	tup;
		Oid			typid;
		char	   *seqname;

		if (!sequenceIsOwned(seqid, DEPENDENCY_AUTO, &owner, &attnum))
			continue;
		Assert(owner == relid);
		tup = SearchSysCache1(SEQRELID, ObjectIdGetDatum(seqid));
		if (!HeapTupleIsValid(tup))
			elog(ERROR, "cache lookup failed for sequence %u", seqid);
		typid = ((Form_pg_sequence) GETSTRUCT(tup))->seqtypid;
		ReleaseSysCache(tup);

		seqname = quote_qualified_identifier(schema, get_rel_name(seqid));
		appendStringInfo(ddl, "; CREATE SEQUENCE %s AS %s", seqname,
						 format_type_be_qualified(typid));
		append_sequence_options(ddl, seqid, NIL);
		appendStringInfo(post, "; ALTER SEQUENCE %s OWNED BY %s.%s.%s",
						 seqname, quote_identifier(schema), quote_identifier(table),
						 quote_identifier(get_attname(relid, attnum, false)));
	}
}

static char *
build_bootstrap_sql(Relation rel, const char *schema, const char *table)
{
	Oid			relid = RelationGetRelid(rel);
	TupleDesc	desc = RelationGetDescr(rel);
	SysScanDesc scan;
	HeapTuple	tup;
	List	   *con_indexes = NIL;
	List	   *indexes = RelationGetIndexList(rel);
	ListCell   *lc;
	char	   *cmt;
	StringInfoData ddl;
	StringInfoData post;
	StringInfoData checks;
	bool		first_col = true;
	int			i;

	initStringInfo(&ddl);
	initStringInfo(&post);
	initStringInfo(&checks);
	appendStringInfo(&ddl, "CREATE SCHEMA IF NOT EXISTS %s", quote_identifier(schema));
	append_owned_sequences(relid, schema, table, &ddl, &post);
	appendStringInfo(&ddl, "; CREATE TABLE %s.%s (", quote_identifier(schema),
					 quote_identifier(table));

	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped)
			continue;
		if (!first_col)
			appendStringInfoString(&ddl, ", ");
		first_col = false;
		format_column_def(rel, att, &ddl, indexes);
	}

	/*
	 * Declare valid NOT NULL constraints in CREATE TABLE so even identity
	 * and primary key columns keep the publisher's constraint name.
	 * NOT VALID only survives as a later ADD CONSTRAINT.
	 */
	scan = begin_constraint_scan(relid);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(tup);
		StringInfo	dest = con->contype == CONSTRAINT_CHECK ? &checks : &post;

		if (con->contype == CONSTRAINT_NOTNULL && con->convalidated)
			appendStringInfo(&ddl, ", CONSTRAINT %s %s",
							 quote_identifier(NameStr(con->conname)),
							 deparse_constraintdef_safe(con->oid));
		else
			appendStringInfo(dest, "; %s", format_add_constraint(schema, table, con));

		if (OidIsValid(con->conindid))
			con_indexes = lappend_oid(con_indexes, con->conindid);

		cmt = GetComment(con->oid, ConstraintRelationId, 0);
		if (cmt != NULL)
			appendStringInfo(dest, "; COMMENT ON CONSTRAINT %s ON %s.%s IS %s",
							 quote_identifier(NameStr(con->conname)),
							 quote_identifier(schema),
							 quote_identifier(table),
							 quote_literal_cstr(cmt));
	}
	end_catalog_scan(scan);

	appendStringInfoChar(&ddl, ')');
	appendStringInfoString(&ddl, post.data);
	/* Constraints create their own indexes, but comments are independent. */
	foreach(lc, indexes)
	{
		Oid			idxoid = lfirst_oid(lc);

		if (!list_member_oid(con_indexes, idxoid))
			appendStringInfo(&ddl, "; %s", deparse_indexdef_safe(idxoid));
		cmt = GetComment(idxoid, RelationRelationId, 0);
		if (cmt != NULL)
			appendStringInfo(&ddl, "; COMMENT ON INDEX %s.%s IS %s",
							 quote_identifier(schema),
							 quote_identifier(get_rel_name(idxoid)),
							 quote_literal_cstr(cmt));
	}

	/* A CHECK may name an index on this table via regclass. */
	appendStringInfoString(&ddl, checks.data);
	if (RelationGetForm(rel)->relreplident != REPLICA_IDENTITY_DEFAULT)
		appendStringInfo(&ddl, "; %s",
						 build_replica_identity_sql(rel, schema, table));

	cmt = GetComment(relid, RelationRelationId, 0);
	if (cmt != NULL)
		appendStringInfo(&ddl, "; COMMENT ON TABLE %s.%s IS %s",
						 quote_identifier(schema),
						 quote_identifier(table),
						 quote_literal_cstr(cmt));

	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped)
			continue;
		cmt = GetComment(relid, RelationRelationId, att->attnum);
		if (cmt != NULL)
			appendStringInfo(&ddl, "; COMMENT ON COLUMN %s.%s.%s IS %s",
							 quote_identifier(schema),
							 quote_identifier(table),
							 quote_identifier(NameStr(att->attname)),
							 quote_literal_cstr(cmt));
	}

	return ddl.data;
}

/*
 * A populated source always requires a pre-existing, synchronized target.
 * Only empty sources can bootstrap a table, possibly several hops away.
 */
static char *
build_register_payload(Relation rel, const char *schema, const char *table)
{
	bool		empty = relation_is_empty(rel);
	char	   *sig = build_column_signature(rel, NULL);

	/* pgoutput may transcode the payload before replay. Count characters. */
	return psprintf("EMPTY=%d;SIGCHR=%d;%s%s", empty ? 1 : 0, pg_mbstrlen(sig), sig,
					empty ? build_bootstrap_sql(rel, schema, table) : "");
}

/* Return the bootstrap SQL after the length-delimited column signature. */
static const char *
parse_register_payload(const char *p, bool *empty, char **sig)
{
	char	   *end;
	long		len;
	int			remaining;
	int			bytes;

	if (strncmp(p, "EMPTY=", 6) != 0 || (p[6] != '0' && p[6] != '1') ||
		strncmp(p + 7, ";SIGCHR=", 8) != 0)
		goto malformed;
	*empty = p[6] == '1';
	p += 15;
	len = strtol(p, &end, 10);
	if (end == p || *end != ';' || len < 0)
		goto malformed;

	p = end + 1;
	remaining = strlen(p);
	if (len > remaining)
		goto malformed;
	bytes = pg_mbcharcliplen(p, remaining, len);
	if (pg_mbstrlen_with_len(p, bytes) != len)
		goto malformed;
	*sig = pnstrdup(p, bytes);
	return p + bytes;

malformed:
	ereport(ERROR,
			(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
			 errmsg("malformed pg_ddlsync register_table payload")));
}

/*
 * Subscribers create the same generated columns and compute them locally.
 * Sending stored values as well would stop native apply on the first write.
 */
static void
check_generated_columns(Oid relid, const Publication *pub)
{
	Relation	rel;
	TupleDesc	desc;
	int			i;

	if (pub->pubgencols_type != PUBLISH_GENCOLS_STORED)
		return;

	rel = try_table_open(relid, AccessShareLock);
	if (!rel)
		return;
	desc = RelationGetDescr(rel);
	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (!att->attisdropped && att->attgenerated == ATTRIBUTE_GENERATED_STORED)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("publication \"%s\" would send stored generated values for table \"%s.%s\", column \"%s\"",
							pub->name, get_namespace_name(RelationGetNamespace(rel)),
							RelationGetRelationName(rel), NameStr(att->attname)),
					 errhint("Set publish_generated_columns = 'none' so the subscriber computes generated values locally.")));
	}
	table_close(rel, AccessShareLock);
}

static void
check_publication_member(Oid relid, const Publication *pub)
{
	HeapTuple	ptup;

	if (strcmp(pub->name, DDLSYNC_PUBLICATION) == 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("publication \"%s\" is reserved for the pg_ddlsync channel",
						DDLSYNC_PUBLICATION)));

	ptup = SearchSysCache2(PUBLICATIONRELMAP,
						   ObjectIdGetDatum(relid),
						   ObjectIdGetDatum(pub->oid));
	if (HeapTupleIsValid(ptup))
	{
		bool		qual_null;
		bool		attrs_null;

		(void) SysCacheGetAttr(PUBLICATIONRELMAP, ptup,
							   Anum_pg_publication_rel_prqual, &qual_null);
		(void) SysCacheGetAttr(PUBLICATIONRELMAP, ptup,
							   Anum_pg_publication_rel_prattrs, &attrs_null);
		ReleaseSysCache(ptup);

		if (!qual_null || !attrs_null)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("publication \"%s\" has a row filter or column list on table \"%s.%s\", which is not supported by pg_ddlsync",
							pub->name, get_namespace_name(get_rel_namespace(relid)),
							get_rel_name(relid))));
	}
	check_generated_columns(relid, pub);
}

static List *
relation_pubnames(Oid relid, bool validate)
{
	List	   *names = NIL;
	ListCell   *lc;

	foreach(lc, relation_all_puboids(relid))
	{
		Oid			pubid = lfirst_oid(lc);
		char	   *name;

		if (validate)
		{
			Publication *pub = GetPublication(pubid);

			check_publication_member(relid, pub);
			name = pub->name;
		}
		else
			name = get_publication_name(pubid, false);
		if (strcmp(name, DDLSYNC_PUBLICATION) != 0)
			names = lappend(names, name);
	}
	return names;
}

/* Explicit membership can use the registry index even on a large publisher. */
static List *
managed_publication_members(Oid registry, Publication *pub, bool include_implicit)
{
	List	   *members = NIL;
	ListCell   *lc;

	if (include_implicit && (pub->alltables || is_schema_publication(pub->oid)))
	{
		foreach(lc, read_managed_relids(registry))
		{
			Oid			relid = lfirst_oid(lc);

			if (list_member_oid(relation_all_puboids(relid), pub->oid))
				members = lappend_oid(members, relid);
		}
	}
	else if (!pub->alltables)
	{
		foreach(lc, GetIncludedPublicationRelations(pub->oid, PUBLICATION_PART_ROOT))
		{
			Oid			relid = lfirst_oid(lc);

			if (is_managed_relid(registry, relid))
				members = lappend_oid(members, relid);
		}
	}
	return members;
}

/* Only stored generated columns need checking on implicit members. */
static void
check_publication_tables(const char *pubname, Oid registry)
{
	Publication *pub = GetPublicationByName(pubname, false);
	bool		stored = pub->pubgencols_type == PUBLISH_GENCOLS_STORED;
	ListCell   *lc;

	foreach(lc, managed_publication_members(registry, pub, stored))
		check_publication_member(lfirst_oid(lc), pub);
}

/*
 * Verify basic table-level prerequisites at registration time.
 */
static void
validate_managed_table(Relation rel)
{
	Oid			relid = RelationGetRelid(rel);
	Form_pg_class relform = RelationGetForm(rel);
	TupleDesc	desc = RelationGetDescr(rel);
	const char *schema = get_namespace_name(RelationGetNamespace(rel));
	const char *table = RelationGetRelationName(rel);
	SysScanDesc scan;
	HeapTuple	tup;
	int			ncols = 0;
	int			i;

	check_schema_allowed(schema);

	/* A column list alone cannot preserve a typed table's dependency. */
	if (OidIsValid(relform->reloftype))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("typed table \"%s.%s\" is not supported by pg_ddlsync",
						schema, table),
				 errhint("Use an ordinary table or detach it from its type with ALTER TABLE ... NOT OF before registration.")));

	if (relform->relkind != RELKIND_RELATION ||
		relform->relpersistence != RELPERSISTENCE_PERMANENT ||
		relform->relam != HEAP_TABLE_AM_OID ||
		relform->relispartition ||
		has_superclass(relid) || find_inheritance_children(relid, NoLock) != NIL)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("pg_ddlsync requires an ordinary permanent heap table without inheritance or partitioning")));

	for (i = 0; i < desc->natts; i++)
	{
		if (!TupleDescAttr(desc, i)->attisdropped)
			ncols++;
	}
	if (ncols == 0)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("zero-column tables are not supported by pg_ddlsync")));

	foreach_oid(seqid, getOwnedSequences(relid))
	{
		if (get_rel_persistence(seqid) != RELPERSISTENCE_PERMANENT)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("unlogged sequence \"%s\" owned by table \"%s.%s\" is not supported by pg_ddlsync",
							get_rel_name(seqid), schema, table),
					 errhint("Use ALTER SEQUENCE ... SET LOGGED before registration.")));
	}

	scan = begin_constraint_scan(relid);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(tup);

		check_constraint_expression(tup);
		if (con->contype == CONSTRAINT_FOREIGN ||
			con->contype == CONSTRAINT_EXCLUSION ||
			con->condeferrable)
		{
			char	   *cname = pstrdup(NameStr(con->conname));

			end_catalog_scan(scan);
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("constraint \"%s\" on table \"%s\" is not supported by pg_ddlsync",
							cname, table),
					 errhint("Foreign keys, exclusion constraints, and deferrable constraints are not supported.")));
		}
	}
	end_catalog_scan(scan);
}

static bool
str_list_member(List *list, const char *str)
{
	ListCell   *lc;

	foreach(lc, list)
	{
		if (strcmp((const char *) lfirst(lc), str) == 0)
			return true;
	}
	return false;
}

static const char *
common_publication(List *names, List *pubs)
{
	ListCell   *lc;

	foreach(lc, names)
	{
		const char *name = lfirst(lc);

		if (str_list_member(pubs, name))
			return name;
	}
	return NULL;
}

static void
capture_constraints(Oid relid, List *cmds, AlterTablePreInfo *info)
{
	SysScanDesc scan;
	HeapTuple	tup;
	List	   *dropped = NIL;
	Bitmapset  *drop_not_null = NULL;
	ListCell   *lc;

	/*
	 * A dropped column also removes its dependent constraints. Use the
	 * dependency index to include non-key columns of UNIQUE indexes too.
	 * Comparing constraint OIDs before and after ALTER would misidentify
	 * ordinary rebuilds during ALTER TYPE as new constraints.
	 */
	foreach(lc, cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);
		AttrNumber	attnum;

		if (cmd->subtype != AT_DropColumn && cmd->subtype != AT_DropNotNull)
			continue;
		attnum = SPI_fnumber(info->desc, cmd->name);
		if (attnum <= 0)
			continue;
		if (cmd->subtype == AT_DropNotNull)
		{
			drop_not_null = bms_add_member(drop_not_null, attnum);
			continue;
		}

		scan = begin_column_dependencies(relid, attnum);
		while (HeapTupleIsValid(tup = systable_getnext(scan)))
		{
			Form_pg_depend dep = (Form_pg_depend) GETSTRUCT(tup);

			if (dep->classid == ConstraintRelationId &&
				dep->deptype == DEPENDENCY_AUTO)
				dropped = lappend_oid(dropped, dep->objid);
		}
		end_catalog_scan(scan);
	}

	scan = begin_constraint_scan(relid);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(tup);
		char	   *name = pstrdup(NameStr(con->conname));

		info->connames = lappend(info->connames, name);
		if (!con->convalidated)
			info->unvalidated = lappend(info->unvalidated, name);
		if (list_member_oid(dropped, con->oid) ||
			(con->contype == CONSTRAINT_NOTNULL &&
			 bms_is_member(extractNotNullColumn(tup), drop_not_null)))
			info->implicit_drops = lappend(info->implicit_drops, name);
	}
	end_catalog_scan(scan);
}

/* -------------------------------------------------------------------------
 * Channel Event Writing & Subscriber Replay (ddlsync_am)
 * -------------------------------------------------------------------------
 */
static void
write_event(Relation channel, const DDLEvent *event, List *pubs,
			TupleTableSlot *input)
{
	TupleTableSlot *slot;
	Datum	   *names;
	ListCell   *lc;
	bool		push_snapshot = !ActiveSnapshotSet();
	const TableAmRoutine *saved_am;
	int			i = 0;

	if (pubs == NIL)
		return;

	names = palloc_array(Datum, list_length(pubs));
	foreach(lc, pubs)
		names[i++] = CStringGetTextDatum((const char *) lfirst(lc));

	slot = table_slot_create(channel, NULL);
	slot->tts_values[CHANNEL_VERSION] = Int16GetDatum(DDLSYNC_PROTOCOL);
	slot->tts_values[CHANNEL_ORIGIN] = CStringGetTextDatum(event->origin);
	slot->tts_values[CHANNEL_EVENT] = UUIDPGetDatum(event->id);
	slot->tts_values[CHANNEL_OPERATION] = CStringGetTextDatum(ddl_operation_names[event->op]);
	slot->tts_values[CHANNEL_SCHEMA] = CStringGetTextDatum(event->schema);
	slot->tts_values[CHANNEL_TABLE] = CStringGetTextDatum(event->table);
	slot->tts_values[CHANNEL_PUBLICATIONS] =
		PointerGetDatum(construct_array_builtin(names, i, TEXTOID));
	slot->tts_values[CHANNEL_SQL] = CStringGetTextDatum(event->sql ? event->sql : "");
	slot->tts_values[CHANNEL_STORED_AT] = TimestampTzGetDatum(GetCurrentTimestamp());

	memset(slot->tts_isnull, false, CHANNEL_NFIELDS * sizeof(bool));
	ExecStoreVirtualTuple(slot);

	if (push_snapshot)
		PushActiveSnapshot(GetTransactionSnapshot());
	saved_am = channel->rd_tableam;
	PG_TRY();
	{
		channel->rd_tableam = GetHeapamTableAmRoutine();
		GetHeapamTableAmRoutine()->tuple_insert(channel, slot,
												GetCurrentCommandId(true),
												0, NULL);
	}
	PG_FINALLY();
	{
		channel->rd_tableam = saved_am;
		if (push_snapshot)
			PopActiveSnapshot();
	}
	PG_END_TRY();

	if (input != NULL)
		input->tts_tid = slot->tts_tid;
	ExecDropSingleTupleTableSlot(slot);
}

static void
emit_event(Oid channel_oid, DDLOperation op, const char *schema,
		   const char *table, List *pubs, const char *sql)
{
	Relation	chanrel;
	DDLEvent	ev = {0};

	if (pubs == NIL)
		return;

	ev.origin = local_origin_node();
	ev.id = DatumGetUUIDP(DirectFunctionCall1(gen_random_uuid, (Datum) 0));
	ev.op = op;
	ev.schema = schema;
	ev.table = table;
	ev.sql = sql ? sql : "";

	chanrel = table_open(channel_oid, RowExclusiveLock);
	write_event(chanrel, &ev, pubs, NULL);
	table_close(chanrel, NoLock);
	CommandCounterIncrement();
}

static char *
format_comment_sql(const char *kind_sql, const char *comment)
{
	if (comment == NULL)
		return psprintf("COMMENT ON %s IS NULL", kind_sql);
	return psprintf("COMMENT ON %s IS %s",
					kind_sql, quote_literal_cstr(comment));
}

/*
 * Replicated rows don't advance the subscriber's identity sequence.  A new
 * bound can therefore reject its local counter even when the publisher did
 * not need RESTART.  In that case alone, restart at the resulting START.
 * Keep the forwarded event unchanged so each downstream checks its counter.
 */
static void
adjust_identity_bounds(Oid relid, AlterTableCmd *cmd, Oid typid)
{
	bool		altertype = cmd->subtype == AT_AlterColumnType;
	List	   *options = altertype ? NIL : castNode(List, cmd->def);
	DefElem    *minval = find_defelem(options, "minvalue");
	DefElem    *maxval = find_defelem(options, "maxvalue");
	AttrNumber	attnum;
	Relation	rel;
	Oid			seqid;
	Datum		data;
	Datum		value;
	bool		isnull;
	int64		last;

	if (!altertype && ((!minval && !maxval) || find_defelem(options, "restart")))
		return;

	attnum = get_attnum(relid, cmd->name);
	if (attnum <= 0)
		return;
	rel = table_open(relid, NoLock);
	seqid = TupleDescAttr(RelationGetDescr(rel), attnum - 1)->attidentity
		? getIdentitySequence(rel, attnum, true) : InvalidOid;
	table_close(rel, NoLock);
	if (!OidIsValid(seqid))
		return;

	/* Match AlterSequence's lock and include a never-called sequence. */
	LockRelationOid(seqid, ShareRowExclusiveLock);
	data = DirectFunctionCall1(pg_get_sequence_data, ObjectIdGetDatum(seqid));
	value = GetAttributeByNum(DatumGetHeapTupleHeader(data), SEQ_COL_LASTVAL, &isnull);
	if (isnull)
		return;
	last = DatumGetInt64(value);
	if (altertype)
	{
		if ((typid == INT2OID && (last < PG_INT16_MIN || last > PG_INT16_MAX)) ||
			(typid == INT4OID && (last < PG_INT32_MIN || last > PG_INT32_MAX)))
		{
			/* Core alters the sequence type before any SET IDENTITY runs. */
			LockRelationOid(seqid, AccessExclusiveLock);
			ResetSequence(seqid);
			CommandCounterIncrement();
		}
	}
	else if ((minval && minval->arg && last < defGetInt64(minval)) ||
			 (maxval && maxval->arg && last > defGetInt64(maxval)))
		cmd->def = (Node *) lappend(options, makeDefElem("restart", NULL, -1));
}

static void
prepare_replay_alter(Oid relid, AlterTableStmt *alter)
{
	List	   *types = NIL;

	foreach_node(AlterTableCmd, cmd, alter->cmds)
	{
		Oid			typid = InvalidOid;

		if (cmd->subtype == AT_AddColumn || cmd->subtype == AT_AlterColumnType)
		{
			ColumnDef  *def = castNode(ColumnDef, cmd->def);

			typid = typenameTypeId(NULL, def->typeName);
			if (typid >= FirstUnpinnedObjectId)
				types = list_append_unique_oid(types, typid);
		}
		if (cmd->subtype == AT_SetIdentity || cmd->subtype == AT_AlterColumnType)
			adjust_identity_bounds(relid, cmd, typid);
	}

	/* An ALTER with no publisher enums has no following check event. */
	if (types)
		list_free(expand_type_dependencies(types, 0, NULL));
}

/*
 * A subscriber-only domain rule can be reached solely through an expression,
 * even when the publisher has no enum signature to send. Use the dependencies
 * recorded by PostgreSQL for the new objects, including implicit casts.
 */
static void
check_replay_expressions(Oid relid, Node *stmt)
{
	List	   *types = NIL;

	if (IsA(stmt, IndexStmt))
	{
		const char *name = castNode(IndexStmt, stmt)->idxname;

		/* The publisher deparses indexes and constraints with explicit names. */
		if (name)
		{
			Oid			indexoid = get_relname_relid(name, get_rel_namespace(relid));

			types = queue_expression_types(types, RelationRelationId, indexoid);
		}
	}
	else if (IsA(stmt, AlterTableStmt))
	{
		foreach_node(AlterTableCmd, cmd, castNode(AlterTableStmt, stmt)->cmds)
		{
			const char *name = cmd->name;

			if (cmd->subtype == AT_AddConstraint || cmd->subtype == AT_ValidateConstraint)
			{
				if (cmd->subtype == AT_AddConstraint)
				{
					Constraint *con = castNode(Constraint, cmd->def);

					if (con->contype != CONSTR_CHECK)
						continue;
					name = con->conname;
				}
				if (name)
					types = queue_expression_types(types, ConstraintRelationId,
												   get_relation_constraint_oid(relid, name, false));
			}
			else if (cmd->subtype == AT_AddColumn || cmd->subtype == AT_SetExpression ||
					 (cmd->subtype == AT_ColumnDefault && cmd->def))
			{
				Oid			def;

				if (cmd->subtype == AT_AddColumn)
					name = castNode(ColumnDef, cmd->def)->colname;
				def = GetAttrDefaultOid(relid, get_attnum(relid, name));
				if (OidIsValid(def))
					types = queue_expression_types(types, AttrDefaultRelationId, def);
			}
		}
	}
	if (types)
		list_free(expand_type_dependencies(types, 0, NULL));
}

static void
run_replay_ddl(RawStmt *raw, const char *sql)
{
	PlannedStmt *pstmt = makeNode(PlannedStmt);

	pstmt->commandType = CMD_UTILITY;
	pstmt->utilityStmt = raw->stmt;
	pstmt->stmt_location = raw->stmt_location;
	pstmt->stmt_len = raw->stmt_len;

	ProcessUtility(pstmt, sql, false, PROCESS_UTILITY_QUERY,
				   NULL, NULL, None_Receiver, NULL);
	CommandCounterIncrement();
}

static DDLOperation
lookup_ddl_operation(const char *op_name)
{
	int			i;

	for (i = 1; i < (int) lengthof(ddl_operation_names); i++)
	{
		if (ddl_operation_names[i] != NULL &&
			strcmp(op_name, ddl_operation_names[i]) == 0)
			return (DDLOperation) i;
	}
	return DDL_UNSUPPORTED;
}

/*
 * Take core's heap lock before checking registration, avoiding an upgrade
 * during replay. For an index rename or a comment on an index or constraint,
 * keep the heap stable and let ProcessUtility lock the dependent object.
 */
static LOCKMODE
replay_heap_lockmode(Node *stmt)
{
	if (IsA(stmt, AlterTableStmt))
		return AlterTableGetLockLevel(castNode(AlterTableStmt, stmt)->cmds);
	if (IsA(stmt, IndexStmt))
		return ShareLock;		/* only non-concurrent builds are emitted */
	if (IsA(stmt, CommentStmt))
	{
		ObjectType	type = castNode(CommentStmt, stmt)->objtype;

		return type == OBJECT_INDEX || type == OBJECT_TABCONSTRAINT
			? AccessShareLock : ShareUpdateExclusiveLock;
	}
	if (IsA(stmt, RenameStmt) &&
		castNode(RenameStmt, stmt)->renameType == OBJECT_INDEX)
		return AccessShareLock;
	return AccessExclusiveLock;
}

static Oid
lock_replay_target(Oid registry, const DDLEvent *event, LOCKMODE lockmode)
{
	RangeVar   *target;
	Oid			relid;
	XLogRecPtr	lsn;

	target = makeRangeVar(pstrdup(event->schema), pstrdup(event->table), -1);
	relid = RangeVarGetRelid(target, lockmode, true);
	if (!OidIsValid(relid))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("table \"%s.%s\" does not exist on subscriber",
						event->schema, event->table)));

	if (!is_managed_relid(registry, relid))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("table \"%s.%s\" is not registered in pg_ddlsync on subscriber",
						event->schema, event->table)));

	if (GetSubscriptionRelState(MySubscription->oid, relid, &lsn) != SUBREL_STATE_READY)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("table \"%s.%s\" is not in READY state on subscriber",
						event->schema, event->table)));

	return relid;
}

static void
apply_event(Relation channel, TupleTableSlot *slot, DDLEvent *event,
			const char *op_name)
{
	Oid			registry = ddlsync_registry_oid();
	List	   *forward_pubs = NIL;

	check_schema_allowed(event->schema);
	event->op = lookup_ddl_operation(op_name);
	if (event->op == DDL_UNSUPPORTED)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("unknown pg_ddlsync operation \"%s\"", op_name)));

	if (event->op == DDL_REGISTER_TABLE)
	{
		bool		pub_is_empty;
		char	   *col_sig;
		const char *bootstrap_sql;
		Oid			nspoid;
		Oid			relid;
		bool		needs_mapping = false;

		bootstrap_sql = parse_register_payload(event->sql, &pub_is_empty, &col_sig);

		nspoid = get_namespace_oid(event->schema, true);
		relid = OidIsValid(nspoid)
			? get_relname_relid(event->table, nspoid) : InvalidOid;

		if (!OidIsValid(relid))
		{
			List	   *stmts;
			ListCell   *lc;

			if (!pub_is_empty)
				ereport(ERROR,
						(errcode(ERRCODE_UNDEFINED_TABLE),
						 errmsg("registered table \"%s.%s\" does not exist on subscriber",
								event->schema, event->table),
						 errdetail("Table \"%s.%s\" already contains rows on publisher.",
								   event->schema, event->table),
						 errhint("Either register the table while empty so pg_ddlsync creates it automatically on subscribers, or create the table and run ALTER SUBSCRIPTION ... REFRESH PUBLICATION first.")));

			stmts = raw_parser(bootstrap_sql, RAW_PARSE_DEFAULT);
			foreach(lc, stmts)
				run_replay_ddl(lfirst_node(RawStmt, lc), bootstrap_sql);

			nspoid = get_namespace_oid(event->schema, false);
			relid = get_relname_relid(event->table, nspoid);
			if (!OidIsValid(relid))
				elog(ERROR, "auto-created table \"%s.%s\" not found",
					 event->schema, event->table);

			/* Bootstrap SQL resolves type names to the subscriber's own types. */
			{
				Relation	created = table_open(relid, AccessShareLock);

				(void) build_column_signature(created, col_sig);
				table_close(created, NoLock);
			}
			needs_mapping = true;
		}
		else
		{
			Relation	subrel;
			XLogRecPtr	lsn;
			char		srstate;

			LockRelationOid(relid, AccessShareLock);
			subrel = table_open(relid, NoLock);
			validate_managed_table(subrel);
			(void) build_column_signature(subrel, col_sig);

			srstate = GetSubscriptionRelState(MySubscription->oid, relid, &lsn);
			if (srstate == SUBREL_STATE_UNKNOWN && pub_is_empty &&
				relation_is_empty(subrel))
				needs_mapping = true;
			else if (srstate != SUBREL_STATE_READY)
			{
				table_close(subrel, NoLock);
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
						 errmsg("table \"%s.%s\" is not in READY state on subscriber",
								event->schema, event->table),
						 errhint("Refresh the subscription and wait for initial table sync to finish before calling ddlsync.register_table().")));
			}
			table_close(subrel, NoLock);
		}

		LockRelationOid(registry, RowExclusiveLock);
		forward_pubs = relation_pubnames(relid, true);
		if (needs_mapping)
		{
			AddSubscriptionRelState(MySubscription->oid, relid,
									SUBREL_STATE_READY, InvalidXLogRecPtr,
									false);
			CommandCounterIncrement();
		}
		registry_add_relid(relid);
	}
	else if (event->op == DDL_UNREGISTER_TABLE)
	{
		Oid			nspoid = get_namespace_oid(event->schema, true);
		Oid			relid = OidIsValid(nspoid)
			? get_relname_relid(event->table, nspoid) : InvalidOid;

		if (OidIsValid(relid) && is_managed_relid(registry, relid))
		{
			forward_pubs = relation_pubnames(relid, false);
			registry_remove_relid(relid);
		}
	}
	else if (event->op == DDL_CHECK_ENUMS)
	{
		Oid			relid = lock_replay_target(registry, event, AccessShareLock);
		Relation	subrel = table_open(relid, NoLock);
		StringInfoData sig;

		initStringInfo(&sig);
		append_enum_signature(&sig, subrel, event->sql);
		table_close(subrel, NoLock);
		forward_pubs = relation_pubnames(relid, false);
	}
	else						/* DDL_DROP_TABLE or DDL_EXEC */
	{
		List	   *stmts = raw_parser(event->sql, RAW_PARSE_DEFAULT);
		RawStmt    *raw;
		Oid			relid;

		if (list_length(stmts) != 1)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("pg_ddlsync event must contain exactly one DDL command")));

		raw = linitial_node(RawStmt, stmts);
		relid = lock_replay_target(registry, event, replay_heap_lockmode(raw->stmt));
		forward_pubs = relation_pubnames(relid, false);
		if (IsA(raw->stmt, AlterTableStmt))
			prepare_replay_alter(relid, castNode(AlterTableStmt, raw->stmt));
		run_replay_ddl(raw, event->sql);
		check_replay_expressions(relid, raw->stmt);

		if (event->op == DDL_DROP_TABLE)
			registry_remove_relid(relid);
		else if (forward_pubs != NIL && IsA(raw->stmt, AlterTableStmt))
			(void) relation_pubnames(relid, true);
	}

	if (forward_pubs != NIL)
		write_event(channel, event, forward_pubs, slot);
}

static Datum
read_field(TupleTableSlot *slot, ChannelField field)
{
	bool		isnull;
	Datum		value = slot_getattr(slot, field + 1, &isnull);

	if (isnull)
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("null value in pg_ddlsync event field \"%s\"",
						channel_fields[field].name)));
	return value;
}

static bool
subscription_matches(const ArrayType *array)
{
	Datum	   *values;
	int			count;
	int			i;
	ListCell   *lc;

	if (array_contains_nulls(array))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("pg_ddlsync event field \"%s\" must not contain null elements",
						channel_fields[CHANNEL_PUBLICATIONS].name)));

	deconstruct_array_builtin(array, TEXTOID, &values, NULL, &count);
	for (i = 0; i < count; i++)
	{
		char	   *name = TextDatumGetCString(values[i]);

		foreach(lc, MySubscription->publications)
		{
			if (strcmp(name, DDLSYNC_PUBLICATION) != 0 &&
				strcmp(name, strVal(lfirst(lc))) == 0)
				return true;
		}
	}
	return false;
}

static void
channel_insert(Relation rel, TupleTableSlot *slot, CommandId cid,
			   uint32 options, BulkInsertStateData *bistate)
{
	DDLEvent	event = {0};
	ArrayType  *publications;
	int16		version;
	int			nestlevel;
	char	   *op;

	if (RelationGetRelid(rel) != ddlsync_channel_oid() ||
		MyLogicalRepWorker == NULL || am_tablesync_worker() ||
		MySubscription == NULL ||
		!list_member(MySubscription->publications, makeString(DDLSYNC_PUBLICATION)))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("ddlsync.ddl_channel accepts only incremental logical replication inserts")));

	check_channel(rel);
	version = DatumGetInt16(read_field(slot, CHANNEL_VERSION));
	if (version != DDLSYNC_PROTOCOL)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("unsupported pg_ddlsync protocol version %d", version),
				 errdetail("This build expects protocol version %d.", DDLSYNC_PROTOCOL),
				 errhint("Drain pending DDL with matching binaries on every hop before upgrading.")));

	publications = DatumGetArrayTypeP(read_field(slot, CHANNEL_PUBLICATIONS));
	slot->tts_tableOid = RelationGetRelid(rel);
	ItemPointerSetInvalid(&slot->tts_tid);

	/* Disabling local capture must never acknowledge a matching event
	 * without applying it. Pause the whole stream via ALTER SUBSCRIPTION. */
	if (!subscription_matches(publications))
		return;

	event.origin = TextDatumGetCString(read_field(slot, CHANNEL_ORIGIN));
	event.id = DatumGetUUIDP(read_field(slot, CHANNEL_EVENT));
	if (strcmp(event.origin, local_origin_node()) == 0)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("pg_ddlsync event returned to its origin node \"%s\"",
						event.origin)));

	op = TextDatumGetCString(read_field(slot, CHANNEL_OPERATION));
	event.schema = TextDatumGetCString(read_field(slot, CHANNEL_SCHEMA));
	event.table = TextDatumGetCString(read_field(slot, CHANNEL_TABLE));
	event.sql = TextDatumGetCString(read_field(slot, CHANNEL_SQL));

	nestlevel = push_ddlsync_sql_settings();
	PG_TRY();
	{
		apply_event(rel, slot, &event, op);
	}
	PG_FINALLY();
	{
		AtEOXact_GUC(false, nestlevel);
	}
	PG_END_TRY();
}

static void
channel_multi_insert(Relation rel, TupleTableSlot **slots, int nslots,
					 CommandId cid, uint32 options, BulkInsertStateData *bistate)
{
	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("COPY into ddlsync.ddl_channel is not supported")));
}

static void
channel_speculative_insert(Relation rel, TupleTableSlot *slot, CommandId cid,
						   uint32 options, BulkInsertStateData *bistate,
						   uint32 specToken)
{
	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("speculative insert is not supported on ddlsync.ddl_channel")));
}

static TM_Result
channel_update(Relation rel, ItemPointer tid, TupleTableSlot *slot,
			   CommandId cid, uint32 options, Snapshot snapshot,
			   Snapshot crosscheck, bool wait, TM_FailureData *tmfd,
			   LockTupleMode *lockmode, TU_UpdateIndexes *update_indexes)
{
	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("UPDATE is not supported on ddlsync.ddl_channel")));
	pg_unreachable();
}

static TM_Result
channel_delete(Relation rel, ItemPointer tid, CommandId cid, uint32 options,
			   Snapshot snapshot, Snapshot crosscheck, bool wait,
			   TM_FailureData *tmfd)
{
	const TableAmRoutine *saved_am;
	TM_Result	res;

	if (MyLogicalRepWorker != NULL)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("replicated DELETE is not supported on ddlsync.ddl_channel")));

	saved_am = rel->rd_tableam;
	PG_TRY();
	{
		rel->rd_tableam = GetHeapamTableAmRoutine();
		res = GetHeapamTableAmRoutine()->tuple_delete(rel, tid, cid,
													  options | TABLE_DELETE_NO_LOGICAL,
													  snapshot, crosscheck, wait, tmfd);
	}
	PG_FINALLY();
	{
		rel->rd_tableam = saved_am;
	}
	PG_END_TRY();
	return res;
}

static Oid
channel_toast_am(Relation rel)
{
	return HEAP_TABLE_AM_OID;
}

Datum
ddlsync_tableam_handler(PG_FUNCTION_ARGS)
{
	static TableAmRoutine am;

	if (am.type == T_Invalid)
	{
		am = *GetHeapamTableAmRoutine();
		am.tuple_insert = channel_insert;
		am.tuple_insert_speculative = channel_speculative_insert;
		am.multi_insert = channel_multi_insert;
		am.tuple_update = channel_update;
		am.tuple_delete = channel_delete;
		am.relation_toast_am = channel_toast_am;
	}
	PG_RETURN_POINTER(&am);
}

/* -------------------------------------------------------------------------
 * Explicit Table Registration & Unregistration SQL Functions
 * -------------------------------------------------------------------------
 */

typedef struct ReadyStream
{
	pid_t		pid;
	NameData	slot;
	List	   *pubs;
	bool		origin_none;
} ReadyStream;

/*
 * START_REPLICATION supplies the publications and origin filter for each stream.
 * The sender reports that command for the lifetime of the stream. Read live
 * activity (a transaction's cached statistics may predate a reconnect), then
 * use the same command parser and identifier splitting as the sender.
 */
static bool
read_stream_options(ReadyStream *stream)
{
	const char *activity = pgstat_get_backend_current_activity(stream->pid, false);
	yyscan_t	scanner;
	Node	   *node = NULL;
	StartReplicationCmd *cmd;
	DefElem    *option;

	/* Clipping can discard a partial multibyte character at the limit. */
	if (activity[0] == '<' ||
		strlen(activity) + pg_database_encoding_max_length() >= pgstat_track_activity_query_size)
		return false;

	replication_scanner_init(activity, &scanner);
	if (!replication_scanner_is_replication_command(scanner) ||
		replication_yyparse(&node, scanner) != 0)
		node = NULL;
	replication_scanner_finish(scanner);

	if (node == NULL || !IsA(node, StartReplicationCmd))
		return false;
	cmd = (StartReplicationCmd *) node;
	if (cmd->kind != REPLICATION_KIND_LOGICAL ||
		strcmp(cmd->slotname, NameStr(stream->slot)) != 0)
		return false;

	option = find_defelem(cmd->options, "publication_names");
	if (option == NULL ||
		!SplitIdentifierString(pstrdup(defGetString(option)), ',', &stream->pubs))
		return false;
	option = find_defelem(cmd->options, "origin");
	stream->origin_none = option &&
		pg_strcasecmp(defGetString(option), LOGICALREP_ORIGIN_NONE) == 0;
	return stream->pubs != NIL;
}

static bool
find_walsnd_state_by_pid(pid_t target_pid, WalSndState *state_out)
{
	int			i;

	if (target_pid <= 0)
		return false;

	for (i = 0; i < max_wal_senders; i++)
	{
		WalSnd	   *walsnd = &WalSndCtl->walsnds[i];
		pid_t		pid;
		WalSndState state;

		SpinLockAcquire(&walsnd->mutex);
		pid = walsnd->pid;
		state = walsnd->state;
		SpinLockRelease(&walsnd->mutex);

		if (pid == target_pid)
		{
			*state_out = state;
			return true;
		}
	}
	return false;
}

/*
 * Verify that pgoutput slots are persistent, active and streaming. For
 * explicitly scoped migrations an unlisted inactive slot can be ignored.
 * Never accept a new sender in the pre-slot startup window.
 */
static ReadyStream *
ready_replication_streams(int *count, List *required)
{
	ReadyStream *streams;
	int			ready_slots = 0;
	bool		has_unready_walsnd = false;
	char		unready_slot[NAMEDATALEN] = {0};
	int			i;

	/* Never allocate, parse commands or raise errors under the slot lock. */
	streams = palloc_array(ReadyStream, max_replication_slots);
	LWLockAcquire(ReplicationSlotControlLock, LW_SHARED);
	for (i = 0; i < max_replication_slots; i++)
	{
		ReplicationSlot *s = &ReplicationSlotCtl->replication_slots[i];
		Oid			dbid;
		ProcNumber	active_proc;
		ReplicationSlotPersistency persistency;
		char		plugin[NAMEDATALEN];
		char		sname[NAMEDATALEN];
		WalSndState ws_state;

		if (!s->in_use)
			continue;

		SpinLockAcquire(&s->mutex);
		dbid = s->data.database;
		active_proc = s->active_proc;
		persistency = s->data.persistency;
		strlcpy(plugin, NameStr(s->data.plugin), sizeof(plugin));
		strlcpy(sname, NameStr(s->data.name), sizeof(sname));
		SpinLockRelease(&s->mutex);

		if (dbid != MyDatabaseId || strcmp(plugin, "pgoutput") != 0)
			continue;

		if (persistency != RS_PERSISTENT || active_proc == INVALID_PROC_NUMBER)
		{
			/* With explicit destinations, unrelated offline slots can wait. */
			if (required && !str_list_member(required, sname))
				continue;
			strlcpy(unready_slot, sname, sizeof(unready_slot));
			break;
		}

		streams[ready_slots].pid = GetPGProcByNumber(active_proc)->pid;
		namestrcpy(&streams[ready_slots].slot, sname);
		if (!find_walsnd_state_by_pid(streams[ready_slots].pid, &ws_state) ||
			ws_state != WALSNDSTATE_STREAMING)
		{
			has_unready_walsnd = true;
			break;
		}
		ready_slots++;
	}
	LWLockRelease(ReplicationSlotControlLock);

	if (unready_slot[0] != '\0')
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("logical replication slot \"%s\" is not ready",
						unready_slot),
				 errhint("Wait until all subscriptions are enabled, synced, and streaming, then retry.")));

	if (!has_unready_walsnd)
	{
		for (i = 0; i < max_wal_senders; i++)
		{
			WalSnd	   *walsnd = &WalSndCtl->walsnds[i];
			pid_t		pid;
			WalSndState state;
			ReplicationKind kind;
			PGPROC	   *proc;

			SpinLockAcquire(&walsnd->mutex);
			pid = walsnd->pid;
			state = walsnd->state;
			kind = walsnd->kind;
			SpinLockRelease(&walsnd->mutex);

			if (pid == 0 || kind != REPLICATION_KIND_LOGICAL ||
				state != WALSNDSTATE_STARTUP)
				continue;

			proc = BackendPidGetProc(pid);
			if (proc != NULL && proc->databaseId == MyDatabaseId)
			{
				has_unready_walsnd = true;
				break;
			}
		}
	}

	if (has_unready_walsnd)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("a logical replication subscriber connection in database \"%s\" is not yet in streaming state",
						get_database_name(MyDatabaseId)),
				 errhint("Wait for subscription setup and initial table sync to finish, then retry.")));

	for (i = 0; i < ready_slots; i++)
	{
		if (!read_stream_options(&streams[i]))
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot verify publications for logical replication slot \"%s\"",
							NameStr(streams[i].slot)),
					 errhint("Enable track_activities on the publisher and ensure track_activity_query_size can hold the full START_REPLICATION command. Reconnect the subscriber and retry.")));
	}
	*count = ready_slots;
	return streams;
}

/* pgoutput combines actions only within one stream for this table. */
static bool
stream_is_unfiltered(const ReadyStream *stream, List *table_pubs)
{
	PublicationActions actions = {0};
	bool		filters_origin = stream->origin_none &&
		OidIsValid(find_incoming_ddlsync_sub(InvalidOid));
	ListCell   *lc;

	if (filters_origin)
		ereport(WARNING,
				(errmsg("logical replication slot \"%s\" filters upstream DDL and rows with origin = none",
						NameStr(stream->slot)),
				 errhint("Set origin = any on the downstream subscription to forward upstream changes.")));

	foreach(lc, table_pubs)
	{
		const char *name = lfirst(lc);
		Publication *pub;

		if (!str_list_member(stream->pubs, name))
			continue;
		pub = GetPublicationByName(name, false);
		actions.pubinsert |= pub->pubactions.pubinsert;
		actions.pubupdate |= pub->pubactions.pubupdate;
		actions.pubdelete |= pub->pubactions.pubdelete;
		actions.pubtruncate |= pub->pubactions.pubtruncate;
		if (actions.pubinsert && actions.pubupdate &&
			actions.pubdelete && actions.pubtruncate)
			return !filters_origin;
	}

	ereport(WARNING,
			(errmsg("logical replication slot \"%s\" does not publish all changes for this table",
					NameStr(stream->slot)),
			 errdetail("The stream omits%s%s%s%s.",
					   actions.pubinsert ? "" : " INSERT", actions.pubupdate ? "" : " UPDATE",
					   actions.pubdelete ? "" : " DELETE", actions.pubtruncate ? "" : " TRUNCATE"),
			 errhint("Check the publish setting of the subscribed business publications.")));
	return false;
}

/* A diagnostic may have no downstream route. Registration requires a match. */
static bool
check_stream_routes(ReadyStream *streams, int count, List *table_pubs,
					bool require_match, List *required, List **observed)
{
	List	   *matched = NIL;
	bool		covered = false;
	bool		complete = true;
	int			i;

	if (require_match && count == 0 && required == NIL)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("no ready logical replication slot found in database \"%s\"",
						get_database_name(MyDatabaseId)),
				 errhint("Verify the subscription and its slot, then wait for streaming before retrying.")));

	for (i = 0; i < count; i++)
	{
		List	   *pubs = streams[i].pubs;
		const char *pub = common_publication(table_pubs, pubs);

		if (!pub)
			continue;
		if (!str_list_member(pubs, DDLSYNC_PUBLICATION))
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("logical replication slot \"%s\" streams publication \"%s\" without \"%s\"",
							NameStr(streams[i].slot), pub, DDLSYNC_PUBLICATION),
					 errhint("Set streaming = off and add p_ddl to the same subscription. Wait for replication to resume and retry.")));
		covered = true;
		if (required)
			matched = lappend(matched, NameStr(streams[i].slot));
		else if (observed)
			matched = lappend(matched, pstrdup(NameStr(streams[i].slot)));

		/* Intentional filters are allowed at registration. */
		if (!require_match && !stream_is_unfiltered(&streams[i], table_pubs))
			complete = false;
	}

	foreach_ptr(char, name, required)
	{
		if (!str_list_member(matched, name))
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("required logical replication slot \"%s\" has no matching stream", name),
					 errhint("Check the slot and its subscription to p_ddl and a publication for this table.")));
	}
	if (observed)
		*observed = required ? required : matched;
	if (required)
		list_free(matched);
	if (require_match && !covered)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("no active pgoutput stream subscribes to a publication for this table"),
				 errhint("Subscribe to p_ddl and a publication containing this table in the same subscription, then retry registration.")));
	return covered && complete;
}

static bool
check_replication_streams(List *table_pubs, bool require_match,
						  List *required, List **observed)
{
	int			count;
	ReadyStream *streams = ready_replication_streams(&count, required);
	bool		covered = check_stream_routes(streams, count, table_pubs,
											 require_match, required, observed);

	pfree(streams);
	return covered;
}

/* Run on any hop, including a subscriber, without changing its registry. */
Datum
ddlsync_check_downstream(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	Relation	rel;
	List	   *pubs;
	bool		covered;

	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("only a superuser can check downstream replication")));

	rel = table_open(relid, AccessShareLock);
	pubs = relation_pubnames(relid, false);
	covered = pubs != NIL && check_replication_streams(pubs, false, NIL, NULL);
	table_close(rel, AccessShareLock);
	PG_RETURN_BOOL(covered);
}

static Relation
open_table_for_reg_op(Oid relid, const char *fnname,
					  bool require_registered, Oid *channel_out)
{
	Relation	rel;
	Oid			registry;

	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("only a superuser can call %s", fnname)));

	*channel_out = ddlsync_channel_oid();
	registry = ddlsync_registry_oid();
	check_core_objects(*channel_out, registry);

	if (OidIsValid(find_incoming_ddlsync_sub(InvalidOid)))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot call %s on a subscriber database", fnname)));

	LockRelationOid(registry, RowExclusiveLock);
	rel = table_open(relid, AccessExclusiveLock);

	if (relid == *channel_out || relid == registry)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("cannot manage pg_ddlsync internal tables")));

	if (require_registered != is_managed_relid(registry, relid))
	{
		char	   *schema = get_namespace_name(RelationGetNamespace(rel));
		char	   *table = RelationGetRelationName(rel);

		if (require_registered)
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_OBJECT),
					 errmsg("table \"%s.%s\" is not registered in pg_ddlsync",
							schema, table),
					 errhint("Call ddlsync.register_table() first.")));
		ereport(ERROR,
				(errcode(ERRCODE_DUPLICATE_OBJECT),
				 errmsg("table \"%s.%s\" is already registered in pg_ddlsync",
						schema, table),
				 errhint("To enroll a new subscriber, call ddlsync.refresh_table() on the publisher.")));
	}

	return rel;
}

static void
send_registration(Oid relid, bool refresh)
{
	Oid			channel;
	Relation	rel;
	char	   *schema;
	char	   *table;
	List	   *pubs;
	char	   *payload;

	rel = open_table_for_reg_op(relid, refresh ? "ddlsync.refresh_table" : "ddlsync.register_table",
								refresh, &channel);
	schema = get_namespace_name(RelationGetNamespace(rel));
	table = pstrdup(RelationGetRelationName(rel));

	pubs = relation_pubnames(relid, true);
	if (pubs == NIL)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("table \"%s.%s\" is not published in any publication",
						schema, table),
				 errhint("Add the table to a publication and ensure subscribers are ready before calling ddlsync.register_table().")));

	validate_managed_table(rel);
	foreach_oid(idxoid, RelationGetIndexList(rel))
		check_published_index(idxoid, schema, table);
	if (ddlsync_require_ready_slot)
		check_replication_streams(pubs, true, NIL, NULL);

	payload = build_register_payload(rel, schema, table);

	if (!refresh)
		registry_add_relid(relid);
	emit_event(channel, DDL_REGISTER_TABLE, schema, table, pubs, payload);

	table_close(rel, NoLock);
}

Datum
ddlsync_register_table(PG_FUNCTION_ARGS)
{
	send_registration(PG_GETARG_OID(0), false);
	PG_RETURN_VOID();
}

Datum
ddlsync_refresh_table(PG_FUNCTION_ARGS)
{
	send_registration(PG_GETARG_OID(0), true);
	PG_RETURN_VOID();
}

Datum
ddlsync_unregister_table(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	Oid			channel;
	Relation	rel;
	char	   *schema;
	char	   *table;
	List	   *pubs;

	rel = open_table_for_reg_op(relid, "ddlsync.unregister_table",
								true, &channel);
	schema = get_namespace_name(RelationGetNamespace(rel));
	table = pstrdup(RelationGetRelationName(rel));

	pubs = relation_pubnames(relid, false);
	registry_remove_relid(relid);
	emit_event(channel, DDL_UNREGISTER_TABLE, schema, table, pubs, "");

	table_close(rel, NoLock);
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------
 * Subscription Validation & ProcessUtility Hook
 * -------------------------------------------------------------------------
 */
static bool
pub_list_has_channel_pub(List *publications)
{
	ListCell   *lc;

	foreach(lc, publications)
	{
		if (strcmp(strVal(lfirst(lc)), DDLSYNC_PUBLICATION) == 0)
			return true;
	}
	return false;
}

static void
check_subscription_pre(Node *stmt, Oid channel, Oid registry)
{
	if (IsA(stmt, CreateSubscriptionStmt))
	{
		CreateSubscriptionStmt *cs = castNode(CreateSubscriptionStmt, stmt);
		DefElem    *twophase;
		DefElem    *streaming;

		if (!pub_list_has_channel_pub(cs->publication))
			return;

		if (!superuser())
			ereport(ERROR,
					(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
					 errmsg("only a superuser can create a pg_ddlsync subscription")));

		check_core_objects(channel, registry);
		LockRelationOid(channel, ShareUpdateExclusiveLock);

		if (OidIsValid(find_incoming_ddlsync_sub(InvalidOid)))
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("only one incoming pg_ddlsync subscription is supported per database")));

		twophase = find_defelem(cs->options, "two_phase");
		if (twophase != NULL && defGetBoolean(twophase))
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("two_phase = true is not supported on a pg_ddlsync subscription")));

		streaming = find_defelem(cs->options, "streaming");
		if (streaming == NULL)
			cs->options = lappend(cs->options,
								  makeDefElem("streaming",
											  (Node *) makeString("off"), -1));
		else if (defGetStreamingMode(streaming) != LOGICALREP_STREAM_OFF)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("streaming must be off on a pg_ddlsync subscription"),
					 errhint("Omit streaming or specify WITH (streaming = off) when subscribing to p_ddl.")));
	}
	else if (IsA(stmt, AlterSubscriptionStmt))
	{
		AlterSubscriptionStmt *as = castNode(AlterSubscriptionStmt, stmt);
		Oid			subid;
		Subscription *sub;
		bool		managed;
		bool		removing_pubs;
		char		substream;
		char		subtwophase;

		subid = GetSysCacheOid2(SUBSCRIPTIONNAME, Anum_pg_subscription_oid,
								ObjectIdGetDatum(MyDatabaseId),
								CStringGetDatum(as->subname));
		if (!OidIsValid(subid))
			return;

		sub = GetSubscription(subid, true);
		if (sub == NULL)
			return;

		managed = pub_list_has_channel_pub(sub->publications);
		removing_pubs = as->kind == ALTER_SUBSCRIPTION_DROP_PUBLICATION ||
			(as->kind == ALTER_SUBSCRIPTION_SET_PUBLICATION &&
			 list_difference(sub->publications, as->publication) != NIL);
		substream = sub->stream;
		subtwophase = sub->twophasestate;
		MemoryContextDelete(sub->cxt);

		/*
		 * Allow attaching p_ddl to an existing running native subscription
		 * via ADD PUBLICATION or SET PUBLICATION, provided safety invariants
		 * hold (single managed subscription, streaming = off, two_phase = off).
		 */
		if (!managed &&
			(as->kind == ALTER_SUBSCRIPTION_ADD_PUBLICATION ||
			 as->kind == ALTER_SUBSCRIPTION_SET_PUBLICATION) &&
			pub_list_has_channel_pub(as->publication))
		{
			DefElem    *refresh = find_defelem(as->options, "refresh");

			if (!superuser())
				ereport(ERROR,
						(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
						 errmsg("only a superuser can attach p_ddl to a subscription")));

			/* Without a refresh, apply skips channel rows with no local mapping. */
			if (refresh != NULL && !defGetBoolean(refresh))
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("cannot attach p_ddl to subscription \"%s\" with refresh = false",
								as->subname),
						 errhint("Omit the refresh option or set refresh = true to initialize the DDL channel.")));

			check_core_objects(channel, registry);
			LockRelationOid(channel, ShareUpdateExclusiveLock);

			if (OidIsValid(find_incoming_ddlsync_sub(subid)))
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("only one incoming pg_ddlsync subscription is supported per database")));

			if (subtwophase != LOGICALREP_TWOPHASE_STATE_DISABLED)
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("two_phase = true is not supported on a pg_ddlsync subscription")));

			if (substream != LOGICALREP_STREAM_OFF)
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("streaming must be off before attaching p_ddl to subscription \"%s\"",
								as->subname),
						 errhint("Run ALTER SUBSCRIPTION %s SET (streaming = off) first.",
								 quote_identifier(as->subname))));
			return;
		}

		if (!managed)
			return;

		/* Protect options on an active pg_ddlsync subscription */
		if (as->kind == ALTER_SUBSCRIPTION_OPTIONS)
		{
			DefElem    *twophase = find_defelem(as->options, "two_phase");
			DefElem    *streaming = find_defelem(as->options, "streaming");

			if (twophase != NULL && defGetBoolean(twophase))
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("two_phase = true is not supported on a pg_ddlsync subscription")));

			if (streaming != NULL &&
				defGetStreamingMode(streaming) != LOGICALREP_STREAM_OFF)
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("streaming must remain off on a pg_ddlsync subscription")));
		}

		if (removing_pubs)
		{
			bool		lists_channel = pub_list_has_channel_pub(as->publication);
			bool		detach = as->kind == ALTER_SUBSCRIPTION_DROP_PUBLICATION
				? lists_channel : !lists_channel;
			DefElem    *refresh = find_defelem(as->options, "refresh");
			Relation	regrel;
			bool		empty;

			/* With refresh, core will compute the remaining routes below. */
			if (!detach && (!refresh || defGetBoolean(refresh)))
				return;

			regrel = table_open(registry, AccessShareLock);
			empty = relation_is_empty(regrel);
			table_close(regrel, AccessShareLock);
			if (empty)
				return;

			if (detach)
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
						 errmsg("cannot detach p_ddl from subscription \"%s\" while tables are registered in pg_ddlsync",
								as->subname),
						 errhint("Unregister or drop managed tables before detaching p_ddl.")));
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot verify registered tables on subscription \"%s\" with refresh = false",
							as->subname),
					 errhint("Keep the default refresh when removing publications.")));
		}
	}
}

static void
sync_subscription_post(DDLCommand *cmd)
{
	Node	   *stmt = cmd->stmt;
	const char *subname;
	Oid			subid;
	XLogRecPtr	lsn;
	bool		check_routes = false;

	if (IsA(stmt, CreateSubscriptionStmt))
		subname = castNode(CreateSubscriptionStmt, stmt)->subname;
	else
	{
		AlterSubscriptionStmt *as = castNode(AlterSubscriptionStmt, stmt);

		subname = as->subname;
		check_routes = as->kind == ALTER_SUBSCRIPTION_ADD_PUBLICATION ||
			as->kind == ALTER_SUBSCRIPTION_DROP_PUBLICATION ||
			as->kind == ALTER_SUBSCRIPTION_SET_PUBLICATION ||
			as->kind == ALTER_SUBSCRIPTION_REFRESH_PUBLICATION;
	}

	subid = GetSysCacheOid2(SUBSCRIPTIONNAME, Anum_pg_subscription_oid,
							ObjectIdGetDatum(MyDatabaseId),
							CStringGetDatum(subname));
	if (!OidIsValid(subid))
		return;

	if (find_incoming_ddlsync_sub(InvalidOid) != subid)
		return;

	/*
	 * Let core compute the union of the remaining publications. An error
	 * here rolls back the publication list and its refreshed mappings.
	 */
	if (check_routes)
	{
		ListCell   *lc;

		foreach(lc, read_managed_relids(cmd->registry))
		{
			Oid			relid = lfirst_oid(lc);

			if (GetSubscriptionRelState(subid, relid, &lsn) == SUBREL_STATE_UNKNOWN)
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
						 errmsg("subscription \"%s\" would no longer cover registered table \"%s.%s\"",
								subname, get_namespace_name(get_rel_namespace(relid)),
								get_rel_name(relid)),
						 errhint("Keep a publication covering this table, or unregister it on the publisher and wait for replay before removing its last publication.")));
		}
	}

	/* Mark ddl_channel immediately READY so no tablesync COPY runs on it */
	if (GetSubscriptionRelState(subid, cmd->channel, &lsn) == SUBREL_STATE_INIT)
	{
		UpdateSubscriptionRelState(subid, cmd->channel, SUBREL_STATE_READY,
								   InvalidXLogRecPtr, false);
		CommandCounterIncrement();
	}
}

static void
append_except_table_if_missing(List **pubobjects, Oid target_relid,
							   const char *relname)
{
	ListCell   *lc;
	PublicationTable *pt;
	PublicationObjSpec *spec;

	foreach(lc, *pubobjects)
	{
		PublicationObjSpec *s = lfirst_node(PublicationObjSpec, lc);

		if (s->pubobjtype == PUBLICATIONOBJ_EXCEPT_TABLE &&
			s->pubtable != NULL && s->pubtable->relation != NULL &&
			RangeVarGetRelid(s->pubtable->relation, NoLock, true) == target_relid)
			return;
	}

	pt = makeNode(PublicationTable);
	pt->relation = makeRangeVar(pstrdup(DDLSYNC_SCHEMA), pstrdup(relname), -1);
	pt->except = true;

	spec = makeNode(PublicationObjSpec);
	spec->pubobjtype = PUBLICATIONOBJ_EXCEPT_TABLE;
	spec->pubtable = pt;
	spec->location = -1;

	*pubobjects = lappend(*pubobjects, spec);
}

static void
ereport_unsupported_managed_ddl(Oid relid)
{
	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("unsupported DDL modification on pg_ddlsync registered table \"%s.%s\"",
					get_namespace_name(get_rel_namespace(relid)),
					get_rel_name(relid))));
}

/* The caller has identified an internal or registered target. */
static bool
subscriber_override(DDLCommand *cmd, Oid relid)
{
	if (relid == cmd->channel || relid == cmd->registry)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot alter or drop pg_ddlsync internal tables")));

	if (cmd->subscriber)
	{
		if (!ddlsync_allow_subscriber_ddl)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot locally modify replicated pg_ddlsync table \"%s.%s\" on subscriber",
							get_namespace_name(get_rel_namespace(relid)),
							get_rel_name(relid)),
					 errdetail("Manual DDL changes on a subscriber may cause synchronization failures and prevent logical replication from advancing."),
					 errhint("To force a local modification on subscriber, set pg_ddlsync.allow_subscriber_ddl = on.")));
		return true;
	}
	return false;
}

static void
prune_dropped_managed_relids(List *managed_relids)
{
	ListCell   *lc;

	foreach(lc, managed_relids)
	{
		Oid			mrelid = lfirst_oid(lc);

		if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(mrelid)))
			registry_remove_relid(mrelid);
	}
}

static Oid
find_managed_rel_in_schema(List *managed_relids, Oid nspoid)
{
	ListCell   *lc;

	if (!OidIsValid(nspoid))
		return InvalidOid;

	foreach(lc, managed_relids)
	{
		Oid			mrelid = lfirst_oid(lc);

		if (SearchSysCacheExists1(RELOID, ObjectIdGetDatum(mrelid)) &&
			get_rel_namespace(mrelid) == nspoid)
			return mrelid;
	}
	return InvalidOid;
}

/* A standalone RESTART only changes sequence state. */
static bool
sequence_restart_only(List *options)
{
	return list_length(options) == 1 && find_defelem(options, "restart");
}

static void
check_column_actions(List *added_or_dropped, const char *name)
{
	if (str_list_member(added_or_dropped, name))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot combine actions on column \"%s\" with its addition or removal in one ALTER TABLE",
						name),
				 errhint("Use separate ALTER TABLE statements in the same transaction.")));
}

/*
 * Classify ALTER TABLE subcommands under the A / B / C model:
 * - Set B (structural changes): validated and synchronized to subscribers
 *   (returns true via has_sync_cmd).
 * - Set C (blacklist): breaks logical replication or single-table invariants
 *   (rejected before execution).
 * - Set A (all remaining operational subcommands: reloptions/autovacuum,
 *   SET STATISTICS/STORAGE/COMPRESSION, OWNER TO, triggers/RLS toggles, etc.):
 *   allowed locally on publisher without emitting channel events.
 */
static bool
validate_alter_table_cmds_pre(AlterTableStmt *alter, Oid relid)
{
	List	   *added_or_dropped = NIL;
	List	   *type_cols = NIL;
	List	   *dropdef_cols = NIL;
	List	   *setdef_cols = NIL;
	List	   *nn_cols = NIL;
	List	   *expr_cols = NIL;
	List	   *ident_cols = NIL;
	List	   *dropped_cons = NIL;
	bool		has_ri = false;
	bool		has_sync_cmd = false;
	ListCell   *lc;

	if (alter->objtype != OBJECT_TABLE)
		return false;

	foreach(lc, alter->cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);

		switch (cmd->subtype)
		{
			/* ---- Set B: Synchronized structural subcommands ---- */
			case AT_AddColumn:
				{
					ColumnDef  *coldef;
					const char *cname;
					ListCell   *clc;

					if (cmd->def == NULL || !IsA(cmd->def, ColumnDef))
						ereport_unsupported_managed_ddl(relid);
					coldef = castNode(ColumnDef, cmd->def);
					cname = coldef->colname;
					check_column_actions(added_or_dropped, cname);

					foreach(clc, coldef->constraints)
					{
						Constraint *c = lfirst_node(Constraint, clc);

						if (c->contype == CONSTR_IDENTITY)
							ereport(ERROR,
									(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
									 errmsg("adding serial or IDENTITY column \"%s\" via ALTER TABLE is not supported by pg_ddlsync",
											cname)));
						/* Inline attributes are separate nodes before parse analysis. */
						if (c->deferrable || c->contype == CONSTR_ATTR_DEFERRABLE ||
							c->contype == CONSTR_ATTR_DEFERRED)
							ereport(ERROR,
									(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
									 errmsg("deferrable constraints on column \"%s\" are not supported by pg_ddlsync",
											cname)));
						if (c->contype == CONSTR_FOREIGN ||
							c->contype == CONSTR_EXCLUSION)
							ereport_unsupported_managed_ddl(relid);
					}
					added_or_dropped = lappend(added_or_dropped, pstrdup(cname));
					has_sync_cmd = true;
					break;
				}

			case AT_DropColumn:
				if (cmd->behavior != DROP_RESTRICT || cmd->name == NULL)
					ereport_unsupported_managed_ddl(relid);
				check_column_actions(added_or_dropped, cmd->name);
				added_or_dropped = lappend(added_or_dropped, pstrdup(cmd->name));
				has_sync_cmd = true;
				break;

			case AT_AlterColumnType:
				if (cmd->def == NULL || !IsA(cmd->def, ColumnDef) ||
					cmd->name == NULL)
					ereport_unsupported_managed_ddl(relid);
				if (castNode(ColumnDef, cmd->def)->raw_default != NULL)
					ereport(ERROR,
							(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
							 errmsg("ALTER COLUMN ... TYPE ... USING is not supported on pg_ddlsync registered tables")));
				if (str_list_member(type_cols, cmd->name))
					ereport_unsupported_managed_ddl(relid);
				type_cols = lappend(type_cols, pstrdup(cmd->name));
				has_sync_cmd = true;
				break;

			case AT_ColumnDefault:
				if (cmd->name == NULL)
					ereport_unsupported_managed_ddl(relid);
				if (cmd->def == NULL)
				{
					if (str_list_member(dropdef_cols, cmd->name))
						ereport_unsupported_managed_ddl(relid);
					dropdef_cols = lappend(dropdef_cols, pstrdup(cmd->name));
				}
				else
				{
					if (str_list_member(setdef_cols, cmd->name))
						ereport_unsupported_managed_ddl(relid);
					setdef_cols = lappend(setdef_cols, pstrdup(cmd->name));
				}
				has_sync_cmd = true;
				break;

			case AT_SetNotNull:
			case AT_DropNotNull:
				if (cmd->name == NULL || str_list_member(nn_cols, cmd->name))
					ereport_unsupported_managed_ddl(relid);
				nn_cols = lappend(nn_cols, pstrdup(cmd->name));
				has_sync_cmd = true;
				break;

			case AT_SetExpression:
			case AT_DropExpression:
				if (cmd->name == NULL ||
					(cmd->subtype == AT_DropExpression && cmd->behavior != DROP_RESTRICT) ||
					str_list_member(expr_cols, cmd->name))
					ereport_unsupported_managed_ddl(relid);
				expr_cols = lappend(expr_cols, pstrdup(cmd->name));
				has_sync_cmd = true;
				break;

			case AT_SetIdentity:
				if (sequence_restart_only(castNode(List, cmd->def)))
					break;
				pg_fallthrough;
			case AT_AddIdentity:
			case AT_DropIdentity:
				if (cmd->subtype == AT_AddIdentity &&
					find_defelem(castNode(Constraint, cmd->def)->options, "unlogged"))
					ereport(ERROR,
							(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
							 errmsg("adding an identity with an unlogged sequence is not supported by pg_ddlsync"),
							 errhint("Omit UNLOGGED or specify LOGGED.")));
				if (cmd->name == NULL ||
					(cmd->subtype == AT_DropIdentity && cmd->behavior != DROP_RESTRICT) ||
					str_list_member(ident_cols, cmd->name))
					ereport_unsupported_managed_ddl(relid);
				ident_cols = lappend(ident_cols, pstrdup(cmd->name));
				has_sync_cmd = true;
				break;

			case AT_AddConstraint:
				if (cmd->def == NULL || !IsA(cmd->def, Constraint))
					ereport_unsupported_managed_ddl(relid);
				{
					Constraint *con = castNode(Constraint, cmd->def);

					if ((con->contype != CONSTR_PRIMARY &&
						 con->contype != CONSTR_UNIQUE &&
						 con->contype != CONSTR_NOTNULL &&
						 con->contype != CONSTR_CHECK) ||
						con->deferrable)
						ereport_unsupported_managed_ddl(relid);
				}
				has_sync_cmd = true;
				break;

			case AT_ValidateConstraint:
				if (cmd->name == NULL)
					ereport_unsupported_managed_ddl(relid);
				has_sync_cmd = true;
				break;

			case AT_DropConstraint:
				if (cmd->name == NULL || cmd->behavior != DROP_RESTRICT ||
					str_list_member(dropped_cons, cmd->name))
					ereport_unsupported_managed_ddl(relid);
				dropped_cons = lappend(dropped_cons, pstrdup(cmd->name));
				has_sync_cmd = true;
				break;

			case AT_ReplicaIdentity:
				if (has_ri)
					ereport_unsupported_managed_ddl(relid);
				has_ri = true;
				has_sync_cmd = true;
				break;

			/* ---- Set C: Blacklist breaking replication invariants ---- */
			case AT_SetUnLogged:
			case AT_SetAccessMethod:
			case AT_AddInherit:
			case AT_DropInherit:
			case AT_AddOf:
			case AT_DropOf:
			case AT_AttachPartition:
			case AT_DetachPartition:
			case AT_DetachPartitionFinalize:
			case AT_AddIndexConstraint:
			case AT_AlterConstraint:
				ereport_unsupported_managed_ddl(relid);
				break;

			/* ---- Set A: Operational / local metadata pass-through ---- */
			default:
				break;
		}
	}

	foreach(lc, alter->cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);

		if ((cmd->subtype == AT_AlterColumnType ||
			 cmd->subtype == AT_ColumnDefault ||
			 cmd->subtype == AT_SetNotNull ||
			 cmd->subtype == AT_DropNotNull ||
			 cmd->subtype == AT_SetExpression ||
			 cmd->subtype == AT_DropExpression ||
			 cmd->subtype == AT_AddIdentity ||
			 cmd->subtype == AT_SetIdentity ||
			 cmd->subtype == AT_DropIdentity) &&
			cmd->name != NULL)
			check_column_actions(added_or_dropped, cmd->name);
	}

	return has_sync_cmd;
}

static AlterTablePreInfo *
capture_alter_pre_info(Oid relid, List *cmds)
{
	AlterTablePreInfo *info = palloc0(sizeof(AlterTablePreInfo));
	Relation	rel = table_open(relid, AccessShareLock);
	TupleDesc	desc = RelationGetDescr(rel);
	int			i;

	/* ALTER invalidates the relcache descriptor. Keep the original types. */
	info->desc = CreateTupleDescCopy(desc);
	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped)
			continue;
		if (att->attgenerated != '\0')
			info->gen_colnames = lappend(info->gen_colnames, pstrdup(NameStr(att->attname)));
		if (att->attidentity != '\0')
			info->ident_colnames = lappend(info->ident_colnames, pstrdup(NameStr(att->attname)));
	}
	capture_constraints(relid, cmds, info);
	table_close(rel, AccessShareLock);
	return info;
}

/*
 * Both nodes evaluate backfills independently. Check the cooked expressions
 * after ALTER TABLE, before emitting any part of a multi-action statement.
 * Existing columns retain their attribute numbers, even across a rewrite.
 */
static void
check_column_rewrite(Relation rel, TupleDesc old_desc, Form_pg_attribute att)
{
	Node	   *expr;

	if (att->attnum > old_desc->natts)
	{
		if (att->attidentity != '\0' ||
			has_owned_sequence(RelationGetRelid(rel), att->attnum))
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("adding serial or IDENTITY column \"%s\" via ALTER TABLE is not supported by pg_ddlsync",
							NameStr(att->attname))));

		/* Match ADD COLUMN, including defaults inherited from a domain. */
		expr = build_column_default(rel, att->attnum);
	}
	else
	{
		Form_pg_attribute old = TupleDescAttr(old_desc, att->attnum - 1);
		Var		   *var;

		if (att->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL ||
			(old->atttypid == att->atttypid && old->atttypmod == att->atttypmod))
			return;

		/* Reconstruct ATPrepAlterColumnType's assignment cast, including I/O. */
		var = makeVar(1, att->attnum, old->atttypid, old->atttypmod,
					  old->attcollation, 0);
		expr = coerce_to_target_type(NULL, (Node *) var, old->atttypid,
									 att->atttypid, att->atttypmod,
									 COERCION_ASSIGNMENT, COERCE_IMPLICIT_CAST, -1);
		if (expr == NULL)
			ereport_unsupported_managed_ddl(RelationGetRelid(rel));
		assign_expr_collations(NULL, expr);
	}

	/* An existing stored column can itself be converted to a numeric type. */
	if (!att->attgenerated || att->attnum <= old_desc->natts)
		check_local_oid(rel, att, expr, false);
	if (expr != NULL && contain_mutable_functions_after_planning((Expr *) expr) &&
		!relation_is_empty(rel))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("pg_ddlsync requires an immutable expression to rewrite column \"%s\" of non-empty table \"%s\"",
						NameStr(att->attname), RelationGetRelationName(rel)),
				 errdetail("The publisher and subscriber could compute different values for existing rows.")));
}

static void emit_command(DDLCommand *cmd, DDLOperation op, const char *sql);

static void
emit_enum_check(DDLCommand *command, Relation rel)
{
	StringInfoData sig;

	if (!command->pubnames)
		return;
	initStringInfo(&sig);
	append_enum_signature(&sig, rel, NULL);
	if (sig.len)
		emit_command(command, DDL_CHECK_ENUMS, sig.data);
}

/*
 * pg_get_constraintdef loses USING INDEX. Keep attachment order because
 * one rename can free the name for the next. Resolve the final index OIDs
 * before formatting any expressions, regardless of subcommand order.
 */
static List *
collect_index_attachments(Relation rel, List *cmds, List **attached, List **remaining)
{
	List	   *renamed = NIL;
	ListCell   *lc;

	foreach(lc, cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);
		Constraint *spec;
		char	   *name;
		char	   *sql;

		if (cmd->subtype != AT_AddConstraint)
			continue;
		spec = castNode(Constraint, cmd->def);
		if (!spec->indexname)
			continue;
		name = spec->conname ? spec->conname : spec->indexname;
		sql = psprintf("ALTER TABLE ONLY %s ADD CONSTRAINT %s %s USING INDEX %s",
					   quote_qualified_identifier(get_namespace_name(RelationGetNamespace(rel)),
												  RelationGetRelationName(rel)),
					   quote_identifier(name),
					   spec->contype == CONSTR_PRIMARY ? "PRIMARY KEY" : "UNIQUE",
					   quote_identifier(spec->indexname));

		if (strcmp(name, spec->indexname) != 0)
			renamed = lappend_oid(renamed, get_relname_relid(name, RelationGetNamespace(rel)));
		*attached = lappend(*attached, name);
		*remaining = lappend(*remaining, sql);
	}
	return renamed;
}

static void
finish_alter_table(DDLCommand *command)
{
	AlterTableStmt *alter = castNode(AlterTableStmt, command->stmt);
	AlterTablePreInfo *pre = command->alter;
	const char *schema = command->schema;
	const char *table = command->table;
	Oid			relid = command->relid;
	Relation	rel = table_open(relid, AccessShareLock);
	TupleDesc	desc = RelationGetDescr(rel);
	List	   *dropped_cons = pre->implicit_drops;
	List	   *dropped_defaults = NIL;
	List	   *attached_cons = NIL;
	List	   *renamed_indexes;
	List	   *remaining = NIL;
	List	   *checks = NIL;
	StringInfoData type_sql = {0};
	StringInfoData expr_sql = {0};
	bool		check_enums = false;
	bool		has_ri = false;
	ListCell   *lc;
	SysScanDesc scan;
	HeapTuple	tup;
	int			ncols = 0;
	int			i;

	if (desc->constr && desc->constr->has_generated_stored)
		(void) relation_pubnames(relid, true);

	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped)
			continue;
		check_column_rewrite(rel, pre->desc, att);
		ncols++;
	}
	if (ncols == 0)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("zero-column tables are not supported by pg_ddlsync")));

	renamed_indexes = collect_index_attachments(rel, alter->cmds, &attached_cons, &remaining);

	/*
	 * Keep core's AT_PASS_DROP order, including DROP IDENTITY before
	 * dropping a named NOT NULL. Collect later actions in the same pass.
	 */
	foreach(lc, alter->cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);

		if (cmd->subtype == AT_ReplicaIdentity)
			has_ri = true;
		else if (cmd->subtype == AT_DropConstraint)
		{
			dropped_cons = lappend(dropped_cons, pstrdup(cmd->name));
			if (str_list_member(pre->connames, cmd->name))
			{
				char	   *sql = psprintf("ALTER TABLE ONLY %s.%s DROP CONSTRAINT %s%s RESTRICT",
										   quote_identifier(schema),
										   quote_identifier(table),
										   cmd->missing_ok ? "IF EXISTS " : "",
										   quote_identifier(cmd->name));

				emit_command(command, DDL_EXEC, sql);
			}
		}
		else if (cmd->subtype == AT_DropColumn &&
				 SPI_fnumber(pre->desc, cmd->name) > 0)
		{
			char	   *sql = psprintf("ALTER TABLE ONLY %s.%s DROP COLUMN %s RESTRICT",
									   quote_identifier(schema),
									   quote_identifier(table),
									   quote_identifier(cmd->name));

			emit_command(command, DDL_EXEC, sql);
		}
		else if (cmd->subtype == AT_DropExpression &&
				 str_list_member(pre->gen_colnames, cmd->name))
		{
			char	   *sql = psprintf("ALTER TABLE ONLY %s.%s ALTER COLUMN %s DROP EXPRESSION",
									   quote_identifier(schema),
									   quote_identifier(table),
									   quote_identifier(cmd->name));

			emit_command(command, DDL_EXEC, sql);
		}
		else if (cmd->subtype == AT_DropIdentity &&
				 str_list_member(pre->ident_colnames, cmd->name))
		{
			char	   *sql = psprintf("ALTER TABLE ONLY %s.%s ALTER COLUMN %s DROP IDENTITY",
									   quote_identifier(schema),
									   quote_identifier(table),
									   quote_identifier(cmd->name));

			emit_command(command, DDL_EXEC, sql);
		}
		else if (cmd->subtype == AT_ColumnDefault && cmd->def == NULL)
		{
			char	   *sql = format_default_change(schema, table, cmd->name, NULL);

			dropped_defaults = lappend(dropped_defaults, cmd->name);
			emit_command(command, DDL_EXEC, sql);
		}
		else if (cmd->subtype == AT_DropNotNull)
		{
			char	   *sql = psprintf("ALTER TABLE ONLY %s.%s ALTER COLUMN %s DROP NOT NULL",
									   quote_identifier(schema),
									   quote_identifier(table),
									   quote_identifier(cmd->name));

			emit_command(command, DDL_EXEC, sql);
		}
		else if (cmd->subtype == AT_AlterColumnType || cmd->subtype == AT_SetExpression)
		{
			AttrNumber	attnum = get_attnum(relid, cmd->name);
			StringInfo	sql = cmd->subtype == AT_AlterColumnType ? &type_sql : &expr_sql;

			if (!AttributeNumberIsValid(attnum))
				elog(ERROR, "altered column \"%s\" not found", cmd->name);

			if (sql->data == NULL)
			{
				initStringInfo(sql);
				appendStringInfo(sql, "ALTER TABLE ONLY %s.%s ",
								 quote_identifier(schema), quote_identifier(table));
			}
			else
				appendStringInfoString(sql, ", ");
			appendStringInfo(sql, "ALTER COLUMN %s ", quote_identifier(cmd->name));
			if (cmd->subtype == AT_AlterColumnType)
				appendStringInfo(sql, "TYPE %s", format_column_type(TupleDescAttr(desc, attnum - 1)));
			else
				appendStringInfo(sql, "SET EXPRESSION AS (%s)",
								 generation_expression(rel, attnum, renamed_indexes));
		}
	}

	/*
	 * PostgreSQL rebuilds shared constraints after all type changes
	 * and resolves new generated columns against the resulting types.
	 */
	if (type_sql.data)
		emit_command(command, DDL_EXEC, type_sql.data);

	foreach(lc, alter->cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);

		if (cmd->subtype == AT_AddColumn)
		{
			const char *cname = castNode(ColumnDef, cmd->def)->colname;
			AttrNumber	attnum;
			Form_pg_attribute att;
			StringInfoData sql;
			bool		inherited;

			if (SPI_fnumber(pre->desc, cname) > 0)
				continue;

			attnum = get_attnum(relid, cname);
			if (!AttributeNumberIsValid(attnum))
				elog(ERROR, "newly added column \"%s\" not found", cname);
			att = TupleDescAttr(desc, attnum - 1);

			initStringInfo(&sql);
			appendStringInfo(&sql, "ALTER TABLE ONLY %s.%s ADD COLUMN ",
							 quote_identifier(schema),
							 quote_identifier(table));
			format_column_def(rel, att, &sql, renamed_indexes);

			/*
			 * Use the publisher's inherited default (including NULL) for
			 * old rows. Drop the temporary override in the same transaction
			 * so later ALTER DOMAIN changes still affect the column.
			 */
			inherited = !att->atthasdef && get_typtype(att->atttypid) == TYPTYPE_DOMAIN;
			if (inherited)
			{
				Node	   *expr = get_typdefault(att->atttypid);

				check_early_index_refs(expr, renamed_indexes);
				appendStringInfo(&sql, " DEFAULT %s",
								 expr ? deparse_catalog_expr(expr, NULL) : "NULL");
			}
			check_enums = true;
			emit_command(command, DDL_EXEC, sql.data);
			if (inherited)
				emit_command(command, DDL_EXEC,
						   format_default_change(schema, table, cname, NULL));
		}
	}

	/* A shared CHECK must see all replacement expressions in one rewrite. */
	if (expr_sql.data)
	{
		check_enums = true;
		emit_command(command, DDL_EXEC, expr_sql.data);
	}

	/*
	 * A column's attnotnull flag does not describe the name or validation
	 * state. Replay the catalog change once, whether it came from a column
	 * clause, SET NOT NULL or ADD CONSTRAINT. Install NOT NULL constraints
	 * before PRIMARY KEY and IDENTITY can create one with a different name.
	 */
	scan = begin_constraint_scan(relid);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(tup);
		const char *name = NameStr(con->conname);
		char	   *sql;

		if (str_list_member(attached_cons, name))
			continue;
		if (!str_list_member(pre->connames, name) ||
			str_list_member(dropped_cons, name))
			sql = format_add_constraint(schema, table, con);
		else if (con->convalidated && str_list_member(pre->unvalidated, name))
			sql = psprintf("ALTER TABLE ONLY %s.%s VALIDATE CONSTRAINT %s",
						   quote_identifier(schema), quote_identifier(table),
						   quote_identifier(name));
		else
			continue;

		check_constraint_expression(tup);
		if (con->contype == CONSTRAINT_NOTNULL)
			emit_command(command, DDL_EXEC, sql);
		else if (con->contype == CONSTRAINT_CHECK)
		{
			check_enums = true;
			checks = lappend(checks, sql);
		}
		else
			remaining = lappend(remaining, sql);
	}
	end_catalog_scan(scan);

	/*
	 * Keep SET DEFAULT and ADD IDENTITY in input order after index
	 * attachments. SET DEFAULT NULL can clear the old default, and a
	 * renamed index can free the new identity sequence's name.
	 */
	foreach(lc, alter->cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);

		if (cmd->subtype == AT_ColumnDefault && cmd->def != NULL)
		{
			AttrNumber	attnum = get_attnum(relid, cmd->name);
			Node	   *expr = TupleDescGetDefault(desc, attnum);
			char	   *sql;

			/* SET DEFAULT NULL can leave no pg_attrdef row. */
			if (!expr && str_list_member(dropped_defaults, cmd->name))
				continue;
			check_enums = true;
			sql = format_default_change(schema, table, cmd->name, expr);
			remaining = lappend(remaining, sql);
		}
		else if ((cmd->subtype == AT_AddIdentity &&
				  !str_list_member(pre->ident_colnames, cmd->name)) ||
				 (cmd->subtype == AT_SetIdentity && !sequence_restart_only(castNode(List, cmd->def))))
		{
			AttrNumber	attnum = get_attnum(relid, cmd->name);
			Form_pg_attribute att = TupleDescAttr(desc, attnum - 1);
			StringInfoData sql;

			initStringInfo(&sql);
			appendStringInfo(&sql, "ALTER TABLE ONLY %s.%s ALTER COLUMN %s",
							 quote_identifier(schema), quote_identifier(table),
							 quote_identifier(cmd->name));
			if (cmd->subtype == AT_AddIdentity)
				appendStringInfoString(&sql, " ADD");
			append_identity_clause(&sql, rel, att, cmd->subtype == AT_AddIdentity
								   ? NIL : castNode(List, cmd->def));
			remaining = lappend(remaining, sql.data);
		}
	}

	/* SET DEFAULT and CHECK can depend on newly created or renamed indexes. */
	foreach(lc, list_concat(remaining, checks))
		emit_command(command, DDL_EXEC, lfirst(lc));

	/* REPLICA IDENTITY */
	if (has_ri)
	{
		char	   *sql = build_replica_identity_sql(rel, schema, table);

		emit_command(command, DDL_EXEC, sql);
	}

	/* One check against the final layout, in the same transaction. */
	if (check_enums || type_sql.data)
		emit_enum_check(command, rel);
	table_close(rel, AccessShareLock);
}

/*
 * Registration and unregistration hold AccessExclusiveLock on the heap until
 * commit. Lock the DDL target first, even for tables that appear unregistered.
 * For an index, take the heap lock before the index lock, as in RemoveRelations.
 * RangeVarGetRelidExtended retries the callback if a name changes while waiting.
 */
typedef struct DDLTarget
{
	bool		drop;
	LOCKMODE	heap_lock;
	Oid			heap_oid;
	Oid			partition_parent;
} DDLTarget;

static void
lock_ddl_heap(const RangeVar *rv, Oid oid, Oid oldoid, void *arg)
{
	DDLTarget  *target = arg;

	if (oid != oldoid && OidIsValid(target->partition_parent))
	{
		UnlockRelationOid(target->partition_parent, AccessExclusiveLock);
		target->partition_parent = InvalidOid;
	}
	if (oid != oldoid && OidIsValid(target->heap_oid))
	{
		UnlockRelationOid(target->heap_oid, target->heap_lock);
		target->heap_oid = InvalidOid;
	}
	if (!OidIsValid(oid))
		return;

	/* DROP also permits the schema owner. Check before taking a strong lock. */
	if (!target->drop ||
		!object_ownercheck(NamespaceRelationId, get_rel_namespace(oid), GetUserId()))
		RangeVarCallbackOwnsRelation(rv, oid, oldoid, NULL);

	if (target->heap_lock != NoLock && oid != oldoid)
	{
		target->heap_oid = IndexGetRelation(oid, true);
		if (OidIsValid(target->heap_oid))
			LockRelationOid(target->heap_oid, target->heap_lock);
	}
	/* Preserve core's lock order even for unregistered partitions. */
	if (target->drop && oid != oldoid && get_rel_relispartition(oid))
	{
		target->partition_parent = get_partition_parent(oid, true);
		if (OidIsValid(target->partition_parent))
			LockRelationOid(target->partition_parent, AccessExclusiveLock);
	}
}

static Oid
lock_ddl_target(RangeVar *rv, bool index, LOCKMODE mode, bool drop)
{
	DDLTarget	target = {0};
	Oid			oid;

	target.drop = drop;
	if (index)
		target.heap_lock = drop ? mode : AccessShareLock;
	oid = RangeVarGetRelidExtended(rv, mode, RVR_MISSING_OK,
								  lock_ddl_heap, &target);
	return OidIsValid(target.heap_oid) ? target.heap_oid : oid;
}

/*
 * Like RenameRelation(), accept either spelling for a relation rename.
 * The callback resolves pg_index and locks the heap before the index,
 * including when the user spelled the command ALTER TABLE.
 */
static Oid
lock_rename_target(RenameStmt *stmt, const char **index_name)
{
	DDLTarget	target = {0};
	LOCKMODE	mode = stmt->renameType == OBJECT_INDEX
		? ShareUpdateExclusiveLock : AccessExclusiveLock;
	Oid			oid;

	if (stmt->renameType == OBJECT_TABLE || stmt->renameType == OBJECT_INDEX)
		target.heap_lock = AccessShareLock;

	for (;;)
	{
		oid = RangeVarGetRelidExtended(stmt->relation, mode, RVR_MISSING_OK,
									   lock_ddl_heap, &target);
		if (OidIsValid(target.heap_oid))
		{
			*index_name = stmt->relation->relname;
			return target.heap_oid;
		}
		if (!OidIsValid(oid) || mode == AccessExclusiveLock)
			return oid;

		/* ALTER INDEX was used to rename a table. Retry at core's level. */
		UnlockRelationOid(oid, mode);
		mode = AccessExclusiveLock;
	}
}

/* Check the same privilege as core before waiting for an exclusive lock. */
static void
check_truncate_acl(const RangeVar *rv, Oid oid, Oid oldoid, void *arg)
{
	if (OidIsValid(oid))
	{
		AclResult	acl = pg_class_aclcheck(oid, GetUserId(), ACL_TRUNCATE);

		if (acl != ACLCHECK_OK)
			aclcheck_error(acl, OBJECT_TABLE, rv->relname);
	}
}

static bool
managed_target(DDLCommand *cmd, Oid relid)
{
	return OidIsValid(relid) &&
		(relid == cmd->channel || relid == cmd->registry ||
		 is_managed_relid(cmd->registry, relid));
}

/* Return true only for publisher changes that should be captured. */
static bool
capture_target(DDLCommand *cmd, Oid relid)
{
	return managed_target(cmd, relid) && !subscriber_override(cmd, relid);
}

/*
 * By default a migration may queue offline. A named list also enables
 * checking, and makes an entirely missing destination observable.
 */
static bool
check_ddl_slot_names(char **newval, void **extra, GucSource source)
{
	char	   *raw = pstrdup(*newval);
	List	   *names;
	bool		ok = SplitGUCList(raw, ',', &names);

	if (**newval && names == NIL)
		ok = false;
	if (ok)
	{
		List	   *seen = NIL;

		foreach_ptr(char, name, names)
		{
			if (!ReplicationSlotValidateName(name, false, DEBUG2) ||
				str_list_member(seen, name))
			{
				ok = false;
				break;
			}
			seen = lappend(seen, name);
		}
		list_free(seen);
	}
	if (!ok)
		GUC_check_errdetail("Use distinct, comma-separated replication slot names.");
	list_free(names);
	pfree(raw);
	return ok;
}

typedef struct MigrationRoute
{
	SubTransactionId subid;
	List	   *pubs;
	List	   *slots;
	bool		explicit_slots;
	struct MigrationRoute *next;
} MigrationRoute;

static MigrationRoute *pending_routes;

static bool
same_names(List *left, List *right)
{
	ListCell   *a;
	ListCell   *b;

	if (list_length(left) != list_length(right))
		return false;
	forboth(a, left, b, right)
	{
		if (strcmp(lfirst(a), lfirst(b)) != 0)
			return false;
	}
	return true;
}

/* The statement context and SET LOCAL values can disappear before COMMIT. */
static void
remember_route(List *pubs, List *slots, bool explicit_slots)
{
	SubTransactionId subid = GetCurrentSubTransactionId();
	MemoryContext old;
	MigrationRoute *route;

	/* Consecutive changes to one route need only one commit-time check. */
	if (pending_routes && pending_routes->subid == subid &&
		explicit_slots == pending_routes->explicit_slots &&
		same_names(pubs, pending_routes->pubs) &&
		same_names(slots, pending_routes->slots))
		return;
	old = MemoryContextSwitchTo(TopTransactionContext);
	route = palloc0_object(MigrationRoute);
	route->subid = subid;
	route->explicit_slots = explicit_slots;
	foreach_ptr(char, pub, pubs)
		route->pubs = lappend(route->pubs, pstrdup(pub));
	foreach_ptr(char, slot, slots)
		route->slots = lappend(route->slots, pstrdup(slot));
	route->next = pending_routes;
	pending_routes = route;
	MemoryContextSwitchTo(old);
}

static void
migration_subxact(SubXactEvent event, SubTransactionId subid,
				  SubTransactionId parent, void *arg)
{
	MigrationRoute *r;

	/* Entries for the innermost savepoint are contiguous at the head. */
	if (event == SUBXACT_EVENT_ABORT_SUB)
	{
		while (pending_routes && pending_routes->subid == subid)
			pending_routes = pending_routes->next;
	}
	else if (event == SUBXACT_EVENT_COMMIT_SUB)
	{
		for (r = pending_routes; r && r->subid == subid; r = r->next)
			r->subid = parent;
	}
}

static void
migration_xact(XactEvent event, void *arg)
{
	if (!pending_routes)
		return;

	/* COMMIT PREPARED may run in another backend without our route list. */
	if (event == XACT_EVENT_PRE_PREPARE)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot prepare a transaction containing guarded pg_ddlsync DDL"),
				 errhint("Commit the migration directly so its replication routes can be checked.")));

	if (event == XACT_EVENT_PRE_COMMIT)
	{
		List	   *required = NIL;
		int			count;
		ReadyStream *streams;

		/*
		 * Check all routes against one snapshot. Any unscoped migration
		 * requires every current slot to be ready. Its previously matched
		 * slots must also still exist and cover the original publications.
		 */
		for (MigrationRoute *r = pending_routes; r; r = r->next)
		{
			if (!r->explicit_slots)
			{
				required = NIL;
				break;
			}
			foreach_ptr(char, slot, r->slots)
			{
				if (!str_list_member(required, slot))
					required = lappend(required, slot);
			}
		}
		streams = ready_replication_streams(&count, required);
		for (MigrationRoute *r = pending_routes; r; r = r->next)
			check_stream_routes(streams, count, r->pubs, true, r->slots, NULL);
		pfree(streams);
	}
	else if (event == XACT_EVENT_COMMIT || event == XACT_EVENT_ABORT ||
			 event == XACT_EVENT_PREPARE)
		pending_routes = NULL;	/* freed with TopTransactionContext */
}

/* Resolve the route before executing the statement, even for a multi-action ALTER. */
static void
save_target(DDLCommand *cmd, Oid relid)
{
	cmd->relid = relid;
	cmd->schema = get_namespace_name(get_rel_namespace(relid));
	cmd->table = get_rel_name(relid);
	cmd->pubnames = relation_pubnames(relid, false);

	if (ddlsync_require_ready_ddl || ddlsync_required_ddl_slots[0])
	{
		List	   *required;

		if (!SplitGUCList(pstrdup(ddlsync_required_ddl_slots), ',', &required))
			elog(ERROR, "invalid pg_ddlsync.required_ddl_slots");
		check_replication_streams(cmd->pubnames, true, required, &cmd->slots);
		cmd->explicit_slots = required != NIL;
	}
}

static void
emit_command(DDLCommand *cmd, DDLOperation op, const char *sql)
{
	emit_event(cmd->channel, op, cmd->schema, cmd->table, cmd->pubnames, sql);

	/* IF [NOT] EXISTS may have produced no event at all. */
	if (cmd->slots)
	{
		remember_route(cmd->pubnames, cmd->slots, cmd->explicit_slots);
		cmd->slots = NIL;
	}
}

/*
 * The named DDL target can be unregistered while the other end of an
 * inheritance link is managed. Check after core has locked both ends in
 * its normal order. CREATE IF NOT EXISTS may have added no link at all.
 */
static void
check_inheritance_peers(DDLCommand *cmd)
{
	foreach_node(RangeVar, peer, cmd->inheritance_peers)
	{
		Oid			oid = RangeVarGetRelid(peer, NoLock, true);

		if (managed_target(cmd, oid) &&
			(get_rel_relispartition(oid) || find_inheritance_children(oid, NoLock) != NIL) &&
			!subscriber_override(cmd, oid))
			ereport_unsupported_managed_ddl(oid);
	}
}

/*
 * An owned sequence is part of the table definition. Independent sequence
 * DDL would leave later defaults or name reuse pointing at different objects.
 */
static void
check_sequence_table(DDLCommand *cmd, Oid relid)
{
	if (capture_target(cmd, relid))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot change a sequence independently of pg_ddlsync registered table \"%s.%s\"",
						get_namespace_name(get_rel_namespace(relid)), get_rel_name(relid)),
				 errhint("Use ALTER TABLE for identity options. Make other structural sequence changes before registration.")));
}

static void
check_sequence_owner(DDLCommand *cmd, Oid seqid)
{
	Oid			owner;
	int32		attnum;

	if (OidIsValid(seqid) && get_rel_relkind(seqid) == RELKIND_SEQUENCE &&
		(sequenceIsOwned(seqid, DEPENDENCY_AUTO, &owner, &attnum) ||
		 sequenceIsOwned(seqid, DEPENDENCY_INTERNAL, &owner, &attnum)))
	{
		LockRelationOid(owner, AccessShareLock);
		check_sequence_table(cmd, owner);
	}
}

/* OWNED BY can also introduce a link from a previously unrelated sequence. */
static void
check_owned_by(DDLCommand *cmd, List *options)
{
	DefElem    *opt = find_defelem(options, "owned_by");
	List	   *names = opt ? castNode(List, opt->arg) : NIL;

	if (list_length(names) > 1)
	{
		List	   *relname = list_copy_head(names, list_length(names) - 1);
		RangeVar   *table = makeRangeVarFromNameList(relname);

		check_sequence_table(cmd, RangeVarGetRelid(table, AccessShareLock, true));
	}
}

static void
prepare_alter_table(DDLCommand *cmd, AlterTableStmt *alter)
{
	LOCKMODE	mode = AlterTableGetLockLevel(alter->cmds);
	Oid			relid = alter->objtype == OBJECT_INDEX
		? lock_ddl_target(alter->relation, true, mode, false)
		: AlterTableLookupRelation(alter, mode);

	if (!OidIsValid(relid))
		return;
	/* Both ALTER SEQUENCE and ALTER TABLE accept SET UNLOGGED. */
	if (get_rel_relkind(relid) == RELKIND_SEQUENCE)
	{
		foreach_node(AlterTableCmd, subcmd, alter->cmds)
			if (subcmd->subtype == AT_SetUnLogged)
				check_sequence_owner(cmd, relid);
		return;
	}
	if (!capture_target(cmd, relid))
	{
		if (alter->objtype != OBJECT_TABLE && alter->objtype != OBJECT_FOREIGN_TABLE)
			return;
		foreach_node(AlterTableCmd, subcmd, alter->cmds)
		{
			if (subcmd->subtype == AT_AddInherit)
				cmd->inheritance_peers = lappend(cmd->inheritance_peers, subcmd->def);
			else if (subcmd->subtype == AT_AttachPartition)
				cmd->inheritance_peers = lappend(cmd->inheritance_peers,
												 castNode(PartitionCmd, subcmd->def)->name);
		}
		if (cmd->inheritance_peers)
			cmd->after = check_inheritance_peers;
		return;
	}
	if (!validate_alter_table_cmds_pre(alter, relid))
		return;
	cmd->alter = capture_alter_pre_info(relid, alter->cmds);
	save_target(cmd, relid);
	cmd->after = finish_alter_table;
}

static void
finish_index(DDLCommand *cmd)
{
	Relation	rel = table_open(cmd->relid, AccessShareLock);
	List	   *new_idxs = list_difference_oid(RelationGetIndexList(rel), cmd->indexes);
	ListCell   *lc;
	bool		check_enums = false;

	/* ShareLock permits another index build to commit in between. */
	foreach(lc, new_idxs)
	{
		Oid			idxoid = lfirst_oid(lc);
		HeapTuple	tuple = SearchSysCache1(RELOID, ObjectIdGetDatum(idxoid));
		bool		ours;

		if (!HeapTupleIsValid(tuple))
			continue;
		ours = TransactionIdIsCurrentTransactionId(HeapTupleHeaderGetXmin(tuple->t_data));
		ReleaseSysCache(tuple);
		if (ours)
		{
			check_enums |= check_published_index(idxoid, cmd->schema, cmd->table);
			emit_command(cmd, DDL_EXEC, deparse_indexdef_safe(idxoid));
		}
	}
	if (check_enums)
		emit_enum_check(cmd, rel);
	table_close(rel, AccessShareLock);
}

static void
prepare_index(DDLCommand *cmd, IndexStmt *index)
{
	LOCKMODE	mode = index->concurrent ? ShareUpdateExclusiveLock : ShareLock;
	Oid			relid = RangeVarGetRelidExtended(index->relation, mode, 0,
												 RangeVarCallbackOwnsRelation, NULL);
	Relation	rel;

	if (!capture_target(cmd, relid))
		return;
	if (index->concurrent)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("CREATE INDEX CONCURRENTLY is not supported on pg_ddlsync tables")));
	if (index->isconstraint || index->tableSpace != NULL)
		ereport_unsupported_managed_ddl(relid);

	rel = table_open(relid, AccessShareLock);
	cmd->indexes = RelationGetIndexList(rel);
	table_close(rel, AccessShareLock);
	save_target(cmd, relid);
	cmd->after = finish_index;
}

static void
finish_rename(DDLCommand *cmd)
{
	RenameStmt *r = castNode(RenameStmt, cmd->stmt);
	const char *name = quote_identifier(r->newname);
	char	   *target = quote_qualified_identifier(cmd->schema,
													cmd->subname ? cmd->subname : cmd->table);
	char	   *sql;

	/* Either spelling of ALTER TABLE / INDEX can rename an index. */
	if (cmd->subname)
		sql = psprintf("ALTER INDEX %s RENAME TO %s", target, name);
	else if (r->renameType == OBJECT_TABLE || r->renameType == OBJECT_INDEX)
		sql = psprintf("ALTER TABLE ONLY %s RENAME TO %s", target, name);
	else
		sql = psprintf("ALTER TABLE ONLY %s RENAME %s %s TO %s", target,
					   r->renameType == OBJECT_COLUMN ? "COLUMN" : "CONSTRAINT",
					   quote_identifier(r->subname), name);
	emit_command(cmd, DDL_EXEC, sql);
}

/*
 * A subscription follows publication names. Remember the old
 * routes only for commands that can remove members or names. Serialize
 * removals with each other and with registration so two transactions can't
 * each rely on a route the other is about to remove.
 */
static void
remember_publication_routes(DDLCommand *cmd, List *publications)
{
	ListCell   *lc;

	LockRelationOid(cmd->registry, ShareRowExclusiveLock);
	if (list_length(publications) == 1)
	{
		Publication *pub = GetPublicationByName(linitial(publications), false);

		cmd->prune = managed_publication_members(cmd->registry, pub, true);
	}
	else
		cmd->prune = read_managed_relids(cmd->registry);

	foreach(lc, cmd->prune)
	{
		Oid			relid = lfirst_oid(lc);
		List	   *names = relation_pubnames(relid, false);
		PublicationRoute *route;

		if (!names || (publications && !common_publication(names, publications)))
			continue;
		route = palloc_object(PublicationRoute);
		route->relid = relid;
		route->names = names;
		cmd->routes = lappend(cmd->routes, route);
	}
}

/* Let core resolve schema membership and ALL TABLES exclusions first. */
static void
check_publication_routes(DDLCommand *cmd)
{
	ReadyStream *streams = NULL;
	int			count = 0;
	ListCell   *lc;

	foreach(lc, cmd->routes)
	{
		PublicationRoute *route = lfirst(lc);
		List	   *names = relation_pubnames(route->relid, false);
		List	   *retained = NIL;
		List	   *slots = NIL;
		const char *removed = NULL;
		ListCell   *pc;
		int			i;

		foreach(pc, route->names)
		{
			char	   *name = lfirst(pc);

			if (str_list_member(names, name))
				retained = lappend(retained, name);
			else
				removed = name;
		}
		if (!removed || !is_managed_relid(cmd->registry, route->relid))
			continue;

		/* A surviving publication must reach every affected stream. */
		if (retained && !streams)
			streams = ready_replication_streams(&count, NIL);
		for (i = 0; i < count; i++)
		{
			const char *previous = common_publication(streams[i].pubs, route->names);

			if (!previous)
				continue;
			slots = lappend(slots, NameStr(streams[i].slot));
			if (!common_publication(streams[i].pubs, retained))
			{
				removed = previous;
				break;
			}
		}
		if (!retained || i < count)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("change to publication \"%s\" would leave registered table \"%s.%s\" without a replication route",
							removed, get_namespace_name(get_rel_namespace(route->relid)),
							get_rel_name(route->relid)),
					 i < count ? errdetail("Logical replication slot \"%s\" would lose coverage.", NameStr(streams[i].slot)) : 0,
					 errhint("Keep a publication covering this table in each subscription, or call ddlsync.unregister_table() and wait for replay first.")));

		/* A subscriber can drop the surviving publication before we commit. */
		if (slots)
			remember_route(retained, slots, false);
	}
}

static void
prepare_rename(DDLCommand *cmd, RenameStmt *r)
{
	Oid			relid;

	if (r->renameType == OBJECT_SCHEMA)
	{
		Oid			nspoid = get_namespace_oid(r->subname, true);
		Oid			hit;

		if (strcmp(r->subname, DDLSYNC_SCHEMA) == 0)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("cannot rename schema \"%s\"", DDLSYNC_SCHEMA)));
		hit = find_managed_rel_in_schema(read_managed_relids(cmd->registry), nspoid);
		if (OidIsValid(hit) && !subscriber_override(cmd, hit))
			ereport_unsupported_managed_ddl(hit);
		return;
	}
	if (r->renameType == OBJECT_PUBLICATION)
	{
		char	   *name = strVal(r->object);

		if (strcmp(name, DDLSYNC_PUBLICATION) == 0)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
					 errmsg("cannot rename publication \"%s\"", DDLSYNC_PUBLICATION)));
		remember_publication_routes(cmd, list_make1(name));
		return;
	}

	if (r->relation == NULL)
		return;
	relid = lock_rename_target(r, &cmd->subname);
	check_sequence_owner(cmd, relid);
	if (!capture_target(cmd, relid))
		return;
	if (r->renameType != OBJECT_TABLE &&
		!(r->renameType == OBJECT_COLUMN && r->relationType == OBJECT_TABLE) &&
		r->renameType != OBJECT_TABCONSTRAINT &&
		r->renameType != OBJECT_INDEX)
		ereport_unsupported_managed_ddl(relid);
	save_target(cmd, relid);
	cmd->after = finish_rename;
}

static void
finish_prune(DDLCommand *cmd)
{
	prune_dropped_managed_relids(cmd->prune ? cmd->prune : read_managed_relids(cmd->registry));
}

/* Only an explicit subscriber override permits indirect removal. */
static void
check_indirect_drop(DDLCommand *cmd, Oid relid)
{
	if (!subscriber_override(cmd, relid))
		ereport_unsupported_managed_ddl(relid);
	cmd->after = finish_prune;
}

/*
 * Core discovers the full dependency graph under lock. Inspect actual
 * deletions instead of maintaining a second traversal of pg_depend.
 */
static void
guard_cascade(ObjectAccessType access, Oid classid, Oid objid,
			  int subid, void *arg)
{
	Oid			relid = InvalidOid;

	if (prev_object_access_hook)
		prev_object_access_hook(access, classid, objid, subid, arg);
	if (access != OAT_DROP)
		return;

	if (classid == RelationRelationId)
		relid = get_rel_relkind(objid) == RELKIND_INDEX
			? IndexGetRelation(objid, true) : objid;
	else if (classid == AttrDefaultRelationId)
		relid = GetAttrDefaultColumnAddress(objid).objectId;
	else if (classid == ConstraintRelationId)
	{
		HeapTuple	tup = SearchSysCache1(CONSTROID, ObjectIdGetDatum(objid));

		if (HeapTupleIsValid(tup))
		{
			relid = ((Form_pg_constraint) GETSTRUCT(tup))->conrelid;
			ReleaseSysCache(tup);
		}
	}

	if (managed_target(cascade_command, relid))
		check_indirect_drop(cascade_command, relid);
}

static bool
is_cascading_drop(Node *stmt)
{
	if (IsA(stmt, AlterTableStmt))
	{
		foreach_node(AlterTableCmd, cmd, castNode(AlterTableStmt, stmt)->cmds)
			if (cmd->behavior == DROP_CASCADE)
				return true;
	}
	if (IsA(stmt, DropOwnedStmt))
		return castNode(DropOwnedStmt, stmt)->behavior == DROP_CASCADE;
	if (IsA(stmt, DropStmt))
	{
		DropStmt   *drop = castNode(DropStmt, stmt);

		/* Uninstalling pg_ddlsync removes the registry itself. */
		return drop->behavior == DROP_CASCADE &&
			!(drop->removeType == OBJECT_EXTENSION &&
			  list_member(drop->objects, makeString("pg_ddlsync")));
	}
	return false;
}

static void
prepare_drop_owned(DDLCommand *cmd, DropOwnedStmt *drop)
{
	ListCell   *lc;
	List	   *roles = NIL;

	/* DROP OWNED can remove publications owned by any of these roles. */
	remember_publication_routes(cmd, NIL);
	foreach(lc, drop->roles)
	{
		Oid			roleid = get_rolespec_oid(lfirst_node(RoleSpec, lc), true);

		if (OidIsValid(roleid))
			roles = lappend_oid(roles, roleid);
	}

	foreach(lc, cmd->prune)
	{
		Oid			relid = lfirst_oid(lc);
		HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));

		if (HeapTupleIsValid(tup))
		{
			Oid			owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;

			ReleaseSysCache(tup);
			if (list_member_oid(roles, owner))
			{
				check_indirect_drop(cmd, relid);
				return;
			}
		}
	}
}

static void
finish_drop(DDLCommand *cmd)
{
	bool		index = cmd->subname != NULL;
	char	   *name = quote_qualified_identifier(cmd->schema, index ? cmd->subname : cmd->table);

	if (!index)
		registry_remove_relid(cmd->relid);
	emit_command(cmd, index ? DDL_EXEC : DDL_DROP_TABLE,
				 psprintf("DROP %s %s RESTRICT", index ? "INDEX" : "TABLE", name));
}

static void
prepare_drop_relation(DDLCommand *cmd, DropStmt *drop)
{
	bool		index = drop->removeType == OBJECT_INDEX;
	LOCKMODE	mode = drop->concurrent ? ShareUpdateExclusiveLock : AccessExclusiveLock;
	ListCell   *lc;

	foreach(lc, drop->objects)
	{
		RangeVar   *rv = makeRangeVarFromNameList(lfirst(lc));
		Oid			rid = lock_ddl_target(rv, index, mode, true);

		if (!managed_target(cmd, rid))
			continue;
		if (subscriber_override(cmd, rid))
		{
			if (!index)
				cmd->after = finish_prune;
			continue;
		}
		if (drop->concurrent)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("DROP INDEX CONCURRENTLY is not supported on pg_ddlsync tables")));
		if (drop->behavior != DROP_RESTRICT || list_length(drop->objects) != 1)
			ereport_unsupported_managed_ddl(rid);

		save_target(cmd, rid);
		if (index)
			cmd->subname = rv->relname;
		cmd->after = finish_drop;
	}
}

static void
prepare_drop(DDLCommand *cmd, DropStmt *drop)
{
	List	   *publications = NIL;
	ListCell   *lc;

	if (drop->removeType == OBJECT_TABLE || drop->removeType == OBJECT_INDEX)
	{
		prepare_drop_relation(cmd, drop);
		return;
	}
	if (drop->removeType == OBJECT_SEQUENCE)
	{
		foreach(lc, drop->objects)
		{
			RangeVar   *rv = makeRangeVarFromNameList(lfirst(lc));

			check_sequence_owner(cmd, lock_ddl_target(rv, false, AccessExclusiveLock, true));
		}
		return;
	}
	if (drop->removeType == OBJECT_SCHEMA)
		cmd->prune = read_managed_relids(cmd->registry);
	else if (drop->removeType != OBJECT_PUBLICATION)
		return;

	foreach(lc, drop->objects)
	{
		Relation	rel = NULL;
		ObjectAddress addr = get_object_address(drop->removeType, lfirst(lc),
												&rel, AccessShareLock, true);

		if (!OidIsValid(addr.objectId))
			continue;
		if (drop->removeType == OBJECT_SCHEMA)
		{
			Oid			hit;

			if (addr.objectId == ddlsync_ext_nspoid())
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("cannot drop schema \"%s\" while pg_ddlsync is installed",
								DDLSYNC_SCHEMA)));
			hit = find_managed_rel_in_schema(cmd->prune, addr.objectId);
			if (OidIsValid(hit))
				check_indirect_drop(cmd, hit);
		}
		else if (addr.objectId == get_publication_oid(DDLSYNC_PUBLICATION, true))
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
					 errmsg("cannot drop publication \"%s\" while pg_ddlsync is installed",
							DDLSYNC_PUBLICATION)));
		else
			publications = lappend(publications, strVal(lfirst(lc)));
	}
	if (publications)
		remember_publication_routes(cmd, publications);
}

static void
finish_comment(DDLCommand *cmd)
{
	CommentStmt *stmt = castNode(CommentStmt, cmd->stmt);
	char	   *name = quote_qualified_identifier(cmd->schema, cmd->table);
	char	   *target;

	if (stmt->objtype == OBJECT_TABLE)
		target = psprintf("TABLE %s", name);
	else if (stmt->objtype == OBJECT_COLUMN)
		target = psprintf("COLUMN %s.%s", name, quote_identifier(cmd->subname));
	else if (stmt->objtype == OBJECT_INDEX)
		target = psprintf("INDEX %s", quote_qualified_identifier(cmd->schema, cmd->subname));
	else
		target = psprintf("CONSTRAINT %s ON %s", quote_identifier(cmd->subname), name);

	emit_command(cmd, DDL_EXEC, format_comment_sql(target, stmt->comment));
}

static void
prepare_comment(DDLCommand *cmd, CommentStmt *cstmt)
{
	Relation	crel = NULL;
	ObjectAddress addr = InvalidObjectAddress;
	Oid			relid = InvalidOid;

	if (cstmt->objtype != OBJECT_TABLE && cstmt->objtype != OBJECT_COLUMN &&
		cstmt->objtype != OBJECT_INDEX && cstmt->objtype != OBJECT_TABCONSTRAINT)
		return;

	if (cstmt->objtype == OBJECT_INDEX)
	{
		RangeVar   *rv = makeRangeVarFromNameList(castNode(List, cstmt->object));

		relid = lock_ddl_target(rv, true, ShareUpdateExclusiveLock, false);
		cmd->subname = rv->relname;
	}
	else
		addr = get_object_address(cstmt->objtype, cstmt->object,
								  &crel, ShareUpdateExclusiveLock, true);
	if (crel != NULL)
	{
		relid = RelationGetRelid(crel);
		if (cstmt->objtype == OBJECT_COLUMN && addr.objectSubId > 0)
		{
			Form_pg_attribute att = TupleDescAttr(RelationGetDescr(crel),
												  addr.objectSubId - 1);

			cmd->subname = pstrdup(NameStr(att->attname));
		}
		else if (cstmt->objtype == OBJECT_TABCONSTRAINT &&
				 OidIsValid(addr.objectId))
		{
			HeapTuple	ctup = SearchSysCache1(CONSTROID,
											   ObjectIdGetDatum(addr.objectId));

			if (HeapTupleIsValid(ctup))
			{
				cmd->subname = pstrdup(NameStr(((Form_pg_constraint) GETSTRUCT(ctup))->conname));
				ReleaseSysCache(ctup);
			}
		}
		relation_close(crel, NoLock);
	}

	if (!capture_target(cmd, relid))
		return;
	/* System columns have no replicated definition. Keep their comments local. */
	if (cstmt->objtype == OBJECT_COLUMN && addr.objectSubId <= 0)
		return;
	save_target(cmd, relid);
	cmd->after = finish_comment;
}

static void
check_truncate(DDLCommand *cmd, TruncateStmt *stmt)
{
	ListCell   *lc;

	foreach(lc, stmt->relations)
	{
		RangeVar   *rv = lfirst_node(RangeVar, lc);
		Oid			rid = RangeVarGetRelidExtended(rv, AccessExclusiveLock, 0,
												   check_truncate_acl, NULL);

		if (rid == cmd->channel || rid == cmd->registry)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("cannot truncate pg_ddlsync internal tables")));
		if (cmd->subscriber && is_managed_relid(cmd->registry, rid))
			(void) subscriber_override(cmd, rid);
	}
}

/*
 * Triggers, rules and policies are local. Protect internal tables on both
 * sides and registered tables on the subscriber.
 */
static void
check_local_change(DDLCommand *cmd, RangeVar *rv, LOCKMODE mode,
				   RangeVarGetRelidCallback callback)
{
	Oid			rid = RangeVarGetRelidExtended(rv, cmd->subscriber ? mode : NoLock,
											   RVR_MISSING_OK, callback, NULL);

	if (rid == cmd->channel || rid == cmd->registry ||
		(cmd->subscriber && is_managed_relid(cmd->registry, rid)))
		(void) subscriber_override(cmd, rid);
}

static void
check_schema_move(DDLCommand *cmd, AlterObjectSchemaStmt *stmt)
{
	if ((stmt->objectType == OBJECT_TABLE || stmt->objectType == OBJECT_INDEX) &&
		stmt->relation)
	{
		Oid			rid = lock_ddl_target(stmt->relation, stmt->objectType == OBJECT_INDEX,
										  AccessExclusiveLock, false);

		if (capture_target(cmd, rid))
			ereport_unsupported_managed_ddl(rid);
	}
}

static void
finish_publication(DDLCommand *cmd)
{
	check_core_objects(cmd->channel, cmd->registry);
	check_publication_tables(cmd->publication, cmd->registry);
}

static void
prepare_publication(DDLCommand *cmd, const char *name, bool all_tables,
					List **objects)
{
	if (all_tables)
	{
		append_except_table_if_missing(objects, cmd->channel, DDLSYNC_CHANNEL);
		append_except_table_if_missing(objects, cmd->registry, DDLSYNC_REGISTRY);
	}
	cmd->publication = name;
	cmd->after = finish_publication;
}

/*
 * Publications cannot belong to extensions. A full pg_dump therefore
 * declares p_ddl and its member separately after CREATE EXTENSION has
 * already installed both. Accept only those two redundant declarations.
 */
static bool
is_redundant_channel_declaration(Node *stmt, DDLCommand *cmd)
{
	Oid			pubid;

	if (IsA(stmt, CreatePublicationStmt))
	{
		CreatePublicationStmt *cp = castNode(CreatePublicationStmt, stmt);
		DefElem    *opt;

		if (strcmp(cp->pubname, DDLSYNC_PUBLICATION) != 0 ||
			cp->for_all_tables || cp->for_all_sequences ||
			cp->pubobjects || list_length(cp->options) != 1)
			return false;
		opt = linitial_node(DefElem, cp->options);
		if (strcmp(opt->defname, "publish") != 0 ||
			opt->arg == NULL || !IsA(opt->arg, String) ||
			strcmp(strVal(opt->arg), "insert") != 0)
			return false;
	}
	else if (IsA(stmt, AlterPublicationStmt))
	{
		AlterPublicationStmt *ap = castNode(AlterPublicationStmt, stmt);
		PublicationObjSpec *spec;
		PublicationTable *pt;

		if (strcmp(ap->pubname, DDLSYNC_PUBLICATION) != 0 ||
			ap->action != AP_AddObjects || ap->options ||
			ap->for_all_tables || ap->for_all_sequences ||
			list_length(ap->pubobjects) != 1)
			return false;
		spec = linitial_node(PublicationObjSpec, ap->pubobjects);
		pt = spec->pubtable;
		if (spec->pubobjtype != PUBLICATIONOBJ_TABLE || !pt ||
			pt->except || pt->whereClause || pt->columns || pt->relation->inh ||
			!pt->relation->schemaname ||
			RangeVarGetRelid(pt->relation, AccessShareLock, true) != cmd->channel)
			return false;
	}
	else
		return false;

	pubid = get_publication_oid(DDLSYNC_PUBLICATION, false);
	LockDatabaseObject(PublicationRelationId, pubid, 0, AccessShareLock);
	if (!object_ownercheck(PublicationRelationId, pubid, GetUserId()))
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_PUBLICATION, DDLSYNC_PUBLICATION);
	check_core_objects(cmd->channel, cmd->registry);
	return true;
}

/* Commands that may modify a read-only parse tree. */
static bool
needs_private_tree(Node *stmt)
{
	if (IsA(stmt, CreatePublicationStmt))
		return castNode(CreatePublicationStmt, stmt)->for_all_tables;
	if (IsA(stmt, AlterPublicationStmt))
		return castNode(AlterPublicationStmt, stmt)->for_all_tables;
	return IsA(stmt, CreateSubscriptionStmt);
}

static void
prepare_utility(DDLCommand *cmd, Node *stmt)
{
	cmd->stmt = stmt;
	if (IsA(stmt, CreateSubscriptionStmt) || IsA(stmt, AlterSubscriptionStmt))
	{
		check_subscription_pre(stmt, cmd->channel, cmd->registry);
		cmd->after = sync_subscription_post;
		return;
	}

	cmd->subscriber = OidIsValid(find_incoming_ddlsync_sub(InvalidOid));
	switch (nodeTag(stmt))
	{
		case T_TruncateStmt:
			check_truncate(cmd, castNode(TruncateStmt, stmt));
			break;
		case T_CreateSeqStmt:
			{
				CreateSeqStmt *seq = castNode(CreateSeqStmt, stmt);

				if (!seq->if_not_exists ||
					!OidIsValid(get_relname_relid(seq->sequence->relname,
												 RangeVarGetCreationNamespace(seq->sequence))))
					check_owned_by(cmd, seq->options);
				break;
			}
		case T_AlterSeqStmt:
			{
				AlterSeqStmt *seq = castNode(AlterSeqStmt, stmt);
				Oid			seqid;

				if (sequence_restart_only(seq->options))
					break;
				seqid = lock_ddl_target(seq->sequence, false, ShareRowExclusiveLock, false);
				if (OidIsValid(seqid))
				{
					check_sequence_owner(cmd, seqid);
					check_owned_by(cmd, seq->options);
				}
				break;
			}
		case T_CreateStmt:
		case T_CreateForeignTableStmt:
			cmd->inheritance_peers = ((CreateStmt *) stmt)->inhRelations;
			if (cmd->inheritance_peers)
				cmd->after = check_inheritance_peers;
			break;
		case T_AlterTableStmt:
			prepare_alter_table(cmd, castNode(AlterTableStmt, stmt));
			break;
		case T_IndexStmt:
			prepare_index(cmd, castNode(IndexStmt, stmt));
			break;
		case T_RenameStmt:
			prepare_rename(cmd, castNode(RenameStmt, stmt));
			break;
		case T_DropStmt:
			prepare_drop(cmd, castNode(DropStmt, stmt));
			break;
		case T_CommentStmt:
			prepare_comment(cmd, castNode(CommentStmt, stmt));
			break;
		case T_AlterObjectSchemaStmt:
			check_schema_move(cmd, castNode(AlterObjectSchemaStmt, stmt));
			break;
		case T_CreateTrigStmt:
			check_local_change(cmd, castNode(CreateTrigStmt, stmt)->relation,
							   ShareRowExclusiveLock, NULL);
			break;
		case T_RuleStmt:
			check_local_change(cmd, castNode(RuleStmt, stmt)->relation,
							   AccessExclusiveLock, NULL);
			break;
		case T_CreatePolicyStmt:
			check_local_change(cmd, castNode(CreatePolicyStmt, stmt)->table,
							   AccessExclusiveLock, RangeVarCallbackOwnsRelation);
			break;
		case T_DropOwnedStmt:
			prepare_drop_owned(cmd, castNode(DropOwnedStmt, stmt));
			break;
		case T_CreatePublicationStmt:
			{
				CreatePublicationStmt *cp = castNode(CreatePublicationStmt, stmt);

				prepare_publication(cmd, cp->pubname, cp->for_all_tables, &cp->pubobjects);
				break;
			}
		case T_AlterPublicationStmt:
			{
				AlterPublicationStmt *ap = castNode(AlterPublicationStmt, stmt);

				if (strcmp(ap->pubname, DDLSYNC_PUBLICATION) == 0)
					ereport(ERROR,
							(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
							 errmsg("invalid pg_ddlsync channel publication")));
				if (ap->action == AP_SetObjects || ap->action == AP_DropObjects)
					remember_publication_routes(cmd, list_make1(ap->pubname));
				prepare_publication(cmd, ap->pubname, ap->for_all_tables, &ap->pubobjects);
				break;
			}
		default:
			break;
	}
}

/* Keep ordinary commands and replay off the catalog lookup path. */
static bool
should_inspect_utility(Node *stmt, ProcessUtilityContext context)
{
	if (!ddlsync_enabled || stmt == NULL || creating_extension ||
		ddlsync_internal || MyLogicalRepWorker != NULL)
		return false;

	/* CREATE SCHEMA runs its table definitions as subcommands. */
	if (context == PROCESS_UTILITY_SUBCOMMAND &&
		!IsA(stmt, CreateStmt) && !IsA(stmt, CreateForeignTableStmt))
		return false;

	return IsA(stmt, CreateSubscriptionStmt) || IsA(stmt, AlterSubscriptionStmt) ||
		IsA(stmt, TruncateStmt) || GetCommandLogLevel(stmt) == LOGSTMT_DDL;
}

static void
ddlsync_ProcessUtility(PlannedStmt *pstmt, const char *queryString,
					   bool readOnlyTree, ProcessUtilityContext context,
					   ParamListInfo params, QueryEnvironment *queryEnv,
					   DestReceiver *dest, QueryCompletion *qc)
{
	DDLCommand	cmd = {0};
	ProcessUtility_hook_type next = prev_ProcessUtility_hook ?
		prev_ProcessUtility_hook : standard_ProcessUtility;

	if (should_inspect_utility(pstmt->utilityStmt, context))
	{
		cmd.channel = ddlsync_channel_oid();
		cmd.registry = ddlsync_registry_oid();
		if (OidIsValid(cmd.channel) && OidIsValid(cmd.registry))
		{
			if (is_redundant_channel_declaration(pstmt->utilityStmt, &cmd))
			{
				if (qc)
					SetQueryCompletion(qc, CreateCommandTag(pstmt->utilityStmt), 0);
				return;
			}
			if (readOnlyTree && needs_private_tree(pstmt->utilityStmt))
			{
				pstmt = copyObject(pstmt);
				readOnlyTree = false;
			}
			prepare_utility(&cmd, pstmt->utilityStmt);
		}
	}

	/* Install the object hook only while core processes cascading drops. */
	if (cmd.stmt && !cascade_command && is_cascading_drop(cmd.stmt))
	{
		cascade_command = &cmd;
		prev_object_access_hook = object_access_hook;
		object_access_hook = guard_cascade;
		PG_TRY();
		{
			next(pstmt, queryString, readOnlyTree, context,
				 params, queryEnv, dest, qc);
		}
		PG_FINALLY();
		{
			object_access_hook = prev_object_access_hook;
			cascade_command = NULL;
		}
		PG_END_TRY();
	}
	else
		next(pstmt, queryString, readOnlyTree, context,
			 params, queryEnv, dest, qc);

	if (cmd.after != NULL || cmd.routes)
	{
		CommandCounterIncrement();
		if (cmd.after != NULL)
			cmd.after(&cmd);
		if (cmd.routes)
			check_publication_routes(&cmd);
	}
}

void
_PG_init(void)
{
	if (!process_shared_preload_libraries_in_progress)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("pg_ddlsync must be loaded via shared_preload_libraries")));

	DefineCustomBoolVariable("pg_ddlsync.enabled",
							 "Enable pg_ddlsync local DDL capture and guards. Subscribed events always replay.",
							 NULL, &ddlsync_enabled, true, PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_ddlsync.require_ready_slot",
							 "Require ready streaming logical replication slots when calling ddlsync.register_table().",
							 NULL, &ddlsync_require_ready_slot, true, PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_ddlsync.require_ready_ddl",
							 "Require a streaming publication route for local managed DDL.",
							 NULL, &ddlsync_require_ready_ddl, false, PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomStringVariable("pg_ddlsync.required_ddl_slots",
							   "Require these logical replication slots to carry each managed migration.",
							   NULL, &ddlsync_required_ddl_slots, "", PGC_SUSET, GUC_LIST_INPUT,
							   check_ddl_slot_names, NULL, NULL);

	DefineCustomBoolVariable("pg_ddlsync.allow_subscriber_ddl",
							 "Allow forced local DDL modifications on replicated pg_ddlsync tables on a subscriber.",
							 NULL, &ddlsync_allow_subscriber_ddl, false, PGC_SUSET, 0,
							 NULL, NULL, NULL);

	MarkGUCPrefixReserved("pg_ddlsync");
	RegisterXactCallback(migration_xact, NULL);
	RegisterSubXactCallback(migration_subxact, NULL);
	prev_ProcessUtility_hook = ProcessUtility_hook;
	ProcessUtility_hook = ddlsync_ProcessUtility;
}
