/* Test-only raw parse tree inspection. No analysis, catalog lookup or execution. */
#include "postgres.h"

#include "fmgr.h"
#include "lib/stringinfo.h"
#include "parser/parser.h"
#include "utils/builtins.h"

PG_MODULE_MAGIC;
PG_FUNCTION_INFO_V1(ddl_shapes);

static void
column_type(StringInfo out, ColumnDef *col)
{
	TypeName   *type = col->typeName;
	int			parts = type ? list_length(type->names) : 0;

	if (parts == 0 ||
		(parts > 1 && strcmp(strVal(list_nth(type->names, parts - 2)), "pg_catalog") != 0))
		return;
	appendStringInfo(out, " type=%s%s", strVal(llast(type->names)),
					 type->arrayBounds ? "[]" : "");
	if (type->arrayBounds)
		appendStringInfo(out, " dimensions=%d", list_length(type->arrayBounds));
}

Datum
ddl_shapes(PG_FUNCTION_ARGS)
{
	char	   *sql = text_to_cstring(PG_GETARG_TEXT_PP(0));
	StringInfoData out;

	initStringInfo(&out);
	foreach_node(RawStmt, raw, raw_parser(sql, RAW_PARSE_DEFAULT))
	{
		Node	   *stmt = raw->stmt;

		/* Keep actions from different statements in separate groups. */
		appendStringInfoChar(&out, ';');
		if (IsA(stmt, AlterTableStmt))
		{
			AlterTableStmt *alter = (AlterTableStmt *) stmt;

			if (alter->objtype != OBJECT_TABLE && alter->objtype != OBJECT_INDEX)
				continue;
			foreach_node(AlterTableCmd, cmd, alter->cmds)
			{
				appendStringInfo(&out, " %s=%d",
								 alter->objtype == OBJECT_TABLE ? "alter" : "index_alter",
								 cmd->subtype);
				/* Core uses one subtype for several different replay decisions. */
				if (cmd->subtype == AT_ColumnDefault)
				{
					if (!cmd->def)
						appendStringInfoString(&out, " variant=drop_default");
					else if (IsA(cmd->def, A_Const) && castNode(A_Const, cmd->def)->isnull)
						appendStringInfoString(&out, " variant=set_default_null");
					else
						appendStringInfoString(&out, " variant=set_default");
				}
				else if (cmd->subtype == AT_AlterColumnType)
					appendStringInfo(&out, " variant=%s",
									 castNode(ColumnDef, cmd->def)->raw_default ? "type_using" : "type");
				if (cmd->def && IsA(cmd->def, ColumnDef))
					column_type(&out, (ColumnDef *) cmd->def);
				else if (cmd->def && IsA(cmd->def, Constraint))
					appendStringInfo(&out, " constraint=%d", ((Constraint *) cmd->def)->contype);
			}
		}
		else if (IsA(stmt, CreateStmt))
		{
			CreateStmt *create = (CreateStmt *) stmt;
			ListCell   *lc;

			appendStringInfoString(&out, " kind=create_table");
			if (create->partspec)
				appendStringInfoString(&out, " kind=partition_by");
			if (create->partbound)
				appendStringInfoString(&out, " kind=partition_of");
			else if (create->inhRelations)
				appendStringInfoString(&out, " kind=inherits");
			if (create->ofTypename)
				appendStringInfoString(&out, " kind=typed_table");
			foreach(lc, create->tableElts)
			{
				Node	   *elt = lfirst(lc);

				if (IsA(elt, ColumnDef))
					column_type(&out, (ColumnDef *) elt);
				else if (IsA(elt, TableLikeClause))
					appendStringInfoString(&out, " kind=like");
			}
		}
		else if (IsA(stmt, CreateTableAsStmt))
			appendStringInfoString(&out, " kind=ctas");
		else if (IsA(stmt, IndexStmt))
		{
			IndexStmt  *idx = (IndexStmt *) stmt;

			appendStringInfo(&out, " index=%s", idx->accessMethod ? idx->accessMethod : "btree");
			if (idx->unique)
				appendStringInfoString(&out, " kind=unique_index");
			if (idx->indexIncludingParams)
				appendStringInfoString(&out, " kind=include");
			if (idx->whereClause)
				appendStringInfoString(&out, " kind=partial_index");
			if (idx->concurrent)
				appendStringInfoString(&out, " kind=concurrent_index");
		}
		else if (IsA(stmt, DropStmt))
			appendStringInfo(&out, " drop=%d", ((DropStmt *) stmt)->removeType);
		else if (IsA(stmt, AlterObjectSchemaStmt))
			appendStringInfo(&out, " schema=%d", ((AlterObjectSchemaStmt *) stmt)->objectType);
		else if (IsA(stmt, RenameStmt))
			appendStringInfo(&out, " rename=%d", ((RenameStmt *) stmt)->renameType);
		else if (IsA(stmt, CommentStmt))
			appendStringInfo(&out, " comment=%d", ((CommentStmt *) stmt)->objtype);
	}
	PG_RETURN_TEXT_P(cstring_to_text(out.data));
}
