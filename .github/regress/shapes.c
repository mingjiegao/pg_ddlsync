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

	if (type && type->names)
		appendStringInfo(out, " type=%s%s", strVal(llast(type->names)),
						 type->arrayBounds ? "[]" : "");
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
				if (cmd->def && IsA(cmd->def, ColumnDef))
					column_type(&out, (ColumnDef *) cmd->def);
			}
		}
		else if (IsA(stmt, CreateStmt))
		{
			CreateStmt *create = (CreateStmt *) stmt;
			ListCell   *lc;

			foreach(lc, create->tableElts)
			{
				Node	   *elt = lfirst(lc);

				if (IsA(elt, ColumnDef))
					column_type(&out, (ColumnDef *) elt);
			}
		}
		else if (IsA(stmt, IndexStmt))
		{
			const char *method = ((IndexStmt *) stmt)->accessMethod;

			appendStringInfo(&out, " index=%s", method ? method : "btree");
		}
		else if (IsA(stmt, RenameStmt))
			appendStringInfo(&out, " rename=%d", ((RenameStmt *) stmt)->renameType);
		else if (IsA(stmt, CommentStmt))
			appendStringInfo(&out, " comment=%d", ((CommentStmt *) stmt)->objtype);
	}
	PG_RETURN_TEXT_P(cstring_to_text(out.data));
}
