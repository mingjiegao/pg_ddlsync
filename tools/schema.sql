-- One JSON array per property, sorted for a plain diff across two databases.
\set ON_ERROR_STOP on
\set QUIET on
\pset tuples_only on
\pset format unaligned
\if :{?table}
\else
    \set table ''
\endif

BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog;
SET LOCAL quote_all_identifiers = off;
SET LOCAL DateStyle = 'ISO, YMD';
SET LOCAL IntervalStyle = 'postgres';
SET LOCAL TimeZone = 'UTC';
SET LOCAL bytea_output = 'hex';
SET LOCAL extra_float_digits = 3;

-- A named target also reports an absent table or missing registration.
WITH targets AS (
    SELECT relid FROM ddlsync.managed_tables WHERE :'table' = ''
    UNION ALL
    SELECT to_regclass(:'table') WHERE :'table' <> ''
)
SELECT jsonb_build_array(coalesce(t.relid::regclass::text, :'table'),
                         d.object, d.property, d.value)
FROM targets t
LEFT JOIN pg_class c ON c.oid = t.relid
LEFT JOIN ddlsync.managed_tables m ON m.relid = t.relid
CROSS JOIN LATERAL (
    SELECT 'table' AS object, 'registration' AS property,
           CASE WHEN c.oid IS NULL THEN 'missing table'
                WHEN m.relid IS NULL THEN 'not registered'
                ELSE 'registered' END AS value
    UNION ALL
    SELECT 'table', 'replica identity',
           CASE c.relreplident WHEN 'd' THEN 'default' WHEN 'n' THEN 'nothing'
                WHEN 'f' THEN 'full' WHEN 'i' THEN 'index' END
    UNION ALL
    SELECT 'table', 'column order', string_agg(quote_ident(attname), ', ' ORDER BY attnum)
    FROM pg_attribute WHERE attrelid = c.oid AND attnum > 0 AND NOT attisdropped
    UNION ALL
    SELECT 'column ' || quote_ident(a.attname), p.key, p.val
    FROM pg_attribute a
    JOIN pg_type t ON t.oid = a.atttypid
    LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
    -- A converted serial column can still own its old sequence.
    LEFT JOIN (pg_depend dep JOIN pg_sequence s ON s.seqrelid = dep.objid)
        ON a.attidentity <> '' AND dep.deptype = 'i'
        AND dep.refclassid = 'pg_class'::regclass AND dep.refobjid = a.attrelid
        AND dep.refobjsubid = a.attnum AND dep.classid = 'pg_class'::regclass
        AND dep.objsubid = 0
    CROSS JOIN LATERAL (VALUES
        ('type', format_type(a.atttypid, a.atttypmod)),
        ('array dimensions', CASE WHEN t.typsubscript = 'array_subscript_handler'::regproc
             AND t.typelem <> 0 AND t.typstorage <> 'p' THEN a.attndims::text END),
        ('not null', a.attnotnull::text),
        ('collation', nullif(a.attcollation, 0)::regcollation::text),
        ('identity', CASE a.attidentity WHEN 'a' THEN 'always' WHEN 'd' THEN 'by default' END),
        ('identity start', s.seqstart::text),
        ('identity increment', s.seqincrement::text),
        ('identity minvalue', s.seqmin::text),
        ('identity maxvalue', s.seqmax::text),
        ('identity cache', s.seqcache::text),
        ('identity cycle', s.seqcycle::text),
        (CASE a.attgenerated WHEN 's' THEN 'generated stored' WHEN 'v' THEN 'generated virtual'
              ELSE 'default' END, pg_get_expr(ad.adbin, ad.adrelid))
    ) p(key, val)
    WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
    UNION ALL
    SELECT 'constraint ' || quote_ident(conname), 'definition', pg_get_constraintdef(oid)
    FROM pg_constraint WHERE conrelid = c.oid
    UNION ALL
    SELECT 'index ' || i.indexrelid::regclass::text, p.key, p.val
    FROM pg_index i
    CROSS JOIN LATERAL (VALUES
        ('definition', pg_get_indexdef(i.indexrelid)),
        ('valid', i.indisvalid::text),
        ('replica identity', i.indisreplident::text)
    ) p(key, val)
    WHERE i.indrelid = c.oid
) d
WHERE d.value IS NOT NULL
ORDER BY coalesce(t.relid::regclass::text, :'table') COLLATE "C",
         d.object COLLATE "C", d.property COLLATE "C";
COMMIT;
