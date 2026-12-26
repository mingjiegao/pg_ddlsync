"""Compare upstream table DDL syntax with the SQL exercised by make check."""

import os
import re
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
EXT = Path.cwd()
PG = EXT.parent.parent
REGRESS = PG / "src/test/regress"
DDL = re.compile(
    r"^(?:(?:ALTER|DROP)\s+(?:TABLE|INDEX)|"
    r"CREATE\s+(?:(?:UNLOGGED|GLOBAL|LOCAL|TEMPORARY|TEMP|UNIQUE)\s+)*(?:INDEX|TABLE)|"
    r"COMMENT\s+ON\s+(?:TABLE|INDEX|COLUMN|CONSTRAINT))\b", re.I)
LOG = re.compile(r"^[^\n]*?client backend\[\d+\] [^\n]*?LOG:\s+statement: ([^\n]*(?:\n\t[^\n]*)*)", re.M)


def statements(path, split):
    if path.suffix == ".sql":
        with path.open("rb") as src:
            data = subprocess.check_output([split], stdin=src)
    else:
        # One client statement can be a batch, e.g. SET ROLE ...; CREATE TABLE ...
        batches = LOG.findall(path.read_text(errors="replace"))
        data = subprocess.check_output([split, "--log"], input="\n;\n".join(batches).encode())
    for query in data.decode(errors="replace").split("\0"):
        query = re.sub(r"^(?:\s+|--[^\n]*(?:\n|$)|/\*.*?\*/)*", "", query, flags=re.S)
        if DDL.match(query):
            yield query


def parse(queries, module):
    # Some regression inputs deliberately violate the grammar. Count them
    # separately. Only the test module sees the original SQL as data.
    setup = """
CREATE FUNCTION ddl_shapes(text) RETURNS text AS :'module' LANGUAGE C STRICT;
CREATE FUNCTION parse_only(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN ddl_shapes(q);
EXCEPTION WHEN syntax_error_or_access_rule_violation OR data_exception OR feature_not_supported THEN
    RETURN 'skip';
END $$;
CREATE TEMP TABLE inputs(id int, q text);
COPY inputs FROM STDIN;
"""
    rows = "".join(f"{i}\t{q.encode().hex()}\n" for i, q in enumerate(queries))
    sql = setup + rows + "\\.\nSELECT parse_only(convert_from(decode(q,'hex'),'UTF8')) FROM inputs ORDER BY id;"
    result = subprocess.check_output(
        ["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-v", f"module={module}"],
        input=sql, text=True).splitlines()
    if len(result) != len(queries):
        raise RuntimeError("incomplete raw parser output")
    return dict(zip(queries, result))


def enum_names():
    header = (PG / "src/include/nodes/parsenodes.h").read_text()
    names = {}
    for enum, prefix, keys in (
        ("AlterTableType", "AT_", ("alter", "index_alter")),
        ("ConstrType", "CONSTR_", ("constraint",)),
        ("ObjectType", "OBJECT_", ("rename", "comment", "drop", "schema")),
    ):
        body = header.split("typedef enum " + enum, 1)[1].split("}", 1)[0]
        values = re.findall(rf"^\s*({prefix}\w+)", body, re.M)
        for key in keys:
            names[key] = values
    return names


def collect(files, parsed, builtins, names):
    shapes = defaultdict(dict)
    skipped = 0
    for query, source in files.items():
        if parsed[query] == "skip":
            skipped += 1
            continue
        for stmt in parsed[query].split(";"):
            order = []
            variants = []
            for key, item in re.findall(r"(\w+)=([^\s]+)", stmt):
                if key in names:
                    item = names[key][int(item)]
                if key == "alter":
                    order.append(item)
                    variants.append(item)
                if key == "variant" and variants:
                    variants[-1] = item
                if key == "type":
                    item, _, dimensions = item.rpartition(":")
                    if item not in builtins:
                        continue
                    key = "scalar"
                    if dimensions != "0":
                        key = "array"
                        item += "[]"
                        shapes["dimensions"].setdefault(dimensions, source)
                shapes[key].setdefault(item, source)
            if len(order) > 1:
                shapes["combined"].setdefault(tuple(sorted(set(order))), source)
                shapes["ordered"].setdefault(tuple(order), source)
                if order != variants:
                    shapes["variant_order"].setdefault(tuple(variants), source)
    print(f"  {len(files)} distinct candidate statements, {skipped} unparseable")
    return shapes


def compare(work):
    names = [name for line in (REGRESS / "parallel_schedule").read_text().splitlines()
             if line.startswith("test:") for name in line.split()[1:]]
    logs = sorted((EXT / "tmp_check/log").glob("[0-9][0-9][0-9]_*.log"))
    if not names or not logs:
        raise RuntimeError("missing PG regression schedule or TAP logs")
    inputs = [[REGRESS / "sql" / (name + ".sql") for name in names],
              [*sorted((EXT / "sql").glob("*.sql")), *logs]]
    pg, ext = [{q: f.name for f in paths for q in statements(f, work / "split")}
               for paths in inputs]
    parsed = parse(pg.keys() | ext.keys(), work / "shapes.so")
    types = subprocess.check_output(["psql", "-XqAtc", """
SELECT typname FROM pg_type WHERE typnamespace='pg_catalog'::regnamespace
AND typtype IN ('b','r','m') AND left(typname,1)<>'_'"""], text=True)
    enums = enum_names()
    builtins = set(types.splitlines())
    print(f"PostgreSQL regression ({len(names)} scheduled scripts)")
    reference = collect(pg, parsed, builtins, enums)
    print(f"pg_ddlsync (SQL regression and {len(logs)} node logs)")
    observed = collect(ext, parsed, builtins, enums)
    failed = False
    print("Syntax presence includes expected rejections and local operations.")
    for category in ("alter", "combined", "ordered", "index_alter", "index",
                     "kind", "constraint", "rename", "comment", "schema", "drop",
                     "scalar", "array",
                     "dimensions", "variant", "variant_order"):
        expected = reference[category]
        if not expected:
            raise RuntimeError(f"no upstream examples for {category}")
        missing = expected.keys() - observed[category].keys()
        print(f"{category}: {len(expected)-len(missing)}/{len(expected)}")
        for shape in sorted(missing):
            print(f"  missing {shape} from {expected[shape]}")
        failed |= bool(missing)
    return int(failed)


def main(work):
    (pg_config,) = (PG / "tmp_install").glob("**/bin/pg_config")
    prefix = pg_config.parent.parent
    os.environ.update(PATH=f"{prefix}/bin:{os.environ['PATH']}",
                      LD_LIBRARY_PATH=f"{prefix}/lib:{os.getenv('LD_LIBRARY_PATH', '')}",
                      PGHOST=str(work), PGDATABASE="postgres", PGPORT="58316")
    src = PG / "src"
    cc = os.getenv("CC", "cc")
    subprocess.check_call([cc, f"-I{src}/include", f"-I{src}/interfaces/libpq",
                           HERE / "split.c", src / "fe_utils/libpgfeutils.a",
                           src / "common/libpgcommon.a", src / "port/libpgport.a",
                           f"-L{prefix}/lib", "-lpq", "-lm", "-o", work / "split"])
    subprocess.check_call([cc, "-shared", "-fPIC", f"-I{src}/include",
                           HERE / "shapes.c", "-o", work / "shapes.so"])
    ctl = ["pg_ctl", "-D", work / "data", "-s", "-w"]
    subprocess.check_call(["initdb", "-D", work / "data", "--no-locale", "-E", "UTF8",
                           "--no-sync"], stdout=subprocess.DEVNULL)
    subprocess.check_call(ctl + ["-l", work / "log", "-o", f"-k {work} -h '' -p 58316", "start"])
    try:
        return compare(work)
    finally:
        subprocess.check_call(ctl + ["-m", "fast", "stop"])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        sys.exit(main(Path(directory)))
