/* Use psql's SQL lexer to skip comments, quoted semicolons and COPY data. */
#include "postgres_fe.h"
#include "fe_utils/psqlscan.h"
#include "mb/pg_wchar.h"

/* A quoted psql variable like :'b' in indexing.sql stands for one literal. */
static char *
variable(const char *name, PsqlScanQuoteType quote, void *arg)
{
	return quote == PQUOTE_SQL_LITERAL ? pg_strdup("''") : NULL;
}

static void
emit(PQExpBuffer buf)
{
	if (buf->len)
	{
		fwrite(buf->data, 1, buf->len, stdout);
		putchar(0);
		resetPQExpBuffer(buf);
	}
}

int
main(int argc, char **argv)
{
	bool		log_input = argc == 2 && strcmp(argv[1], "--log") == 0;
	PsqlScanCallbacks callbacks = {.get_variable = variable};
	PsqlScanState scan = psql_scan_create(&callbacks);
	PQExpBuffer sql = createPQExpBuffer();
	char	   *line = NULL;
	size_t		capacity = 0;
	ssize_t		len;
	int			copies = 0;

	while ((len = getline(&line, &capacity, stdin)) >= 0)
	{
		if (len && line[len - 1] == '\n')
			line[--len] = '\0';
		if (copies)
		{
			if (strcmp(line, "\\.") == 0)
				copies--;
			continue;
		}

		psql_scan_setup(scan, line, len, PG_UTF8, true);
		for (;;)
		{
			promptStatus_t prompt;
			PsqlScanResult result = psql_scan(scan, sql, &prompt);

			if (result != PSCAN_SEMICOLON && result != PSCAN_BACKSLASH)
			{
				if (sql->len)
					appendPQExpBufferChar(sql, '\n');
				break;
			}
			/* Server statement logs omit the COPY data. */
			if (!log_input)
				copies = psql_scan_count_copy_from_stdin(scan);
			emit(sql);
			psql_scan_reset(scan);
			if (result == PSCAN_BACKSLASH)
				break;
		}
		psql_scan_finish(scan);
	}
	emit(sql);
	return ferror(stdin) || ferror(stdout);
}
