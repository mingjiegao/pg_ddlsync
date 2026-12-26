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
SET LOCAL lc_monetary = 'C';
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
    WITH RECURSIVE attrs AS (
        SELECT * FROM pg_attribute
        WHERE attrelid = c.oid AND attnum > 0 AND NOT attisdropped
    ), table_exprs AS (
        SELECT 'pg_attrdef'::regclass AS classid, oid FROM pg_attrdef WHERE adrelid = c.oid
        UNION ALL
        SELECT 'pg_constraint'::regclass, oid FROM pg_constraint
        WHERE conrelid = c.oid AND contype = 'c'
        UNION ALL
        SELECT 'pg_class'::regclass, indexrelid FROM pg_index WHERE indrelid = c.oid
    ), expression_types AS NOT MATERIALIZED (
        -- Follow direct references of table expressions, domain defaults and domain checks.
        SELECT d.classid, d.objid, coalesce(f.prorettype, o.oprresult, d.refobjid) AS typid
        FROM pg_depend d
        LEFT JOIN pg_proc f ON d.refclassid = 'pg_proc'::regclass AND d.refobjid = f.oid
        LEFT JOIN pg_operator o ON d.refclassid = 'pg_operator'::regclass AND o.oid = d.refobjid
        WHERE d.refclassid = 'pg_type'::regclass OR f.oid IS NOT NULL OR o.oid IS NOT NULL
    ), types(oid) AS (
        -- Visit shared subtypes once per table, independently of local OIDs.
        SELECT atttypid FROM attrs
        UNION
        -- A generated boolean can compare enum constants without an enum column.
        SELECT e.typid
        FROM table_exprs src JOIN expression_types e
          ON e.classid = src.classid AND e.objid = src.oid
        UNION
        SELECT child.oid
        FROM types t JOIN pg_type ty ON ty.oid = t.oid
        CROSS JOIN LATERAL (
            SELECT ty.typelem WHERE ty.typsubscript = 'array_subscript_handler'::regproc
            UNION ALL
            SELECT ty.typbasetype WHERE ty.typtype = 'd'
            UNION ALL
            SELECT e.typid FROM expression_types e
            WHERE ty.typtype = 'd' AND ty.typdefaultbin IS NOT NULL
                AND e.classid = 'pg_type'::regclass AND e.objid = ty.oid
            UNION ALL
            SELECT e.typid FROM pg_constraint con JOIN expression_types e
              ON e.classid = 'pg_constraint'::regclass AND e.objid = con.oid
            WHERE ty.typtype = 'd' AND con.contypid = ty.oid AND con.contype = 'c'
            UNION ALL
            SELECT rngtypid FROM pg_range WHERE rngmultitypid = ty.oid
            UNION ALL
            SELECT rngsubtype FROM pg_range WHERE rngtypid = ty.oid
            UNION ALL
            SELECT atttypid FROM pg_attribute
            WHERE attrelid = ty.typrelid AND ty.typtype = 'c'
                AND attnum > 0 AND NOT attisdropped
        ) child(oid)
        WHERE child.oid <> 0
    ), expression_deps AS (
        -- An expression may use a collation absent from all column declarations.
        SELECT DISTINCT d.refclassid, d.refobjid
        FROM (
            SELECT classid, oid FROM table_exprs
            UNION ALL
            SELECT 'pg_constraint'::regclass, oid FROM pg_constraint WHERE contypid IN (SELECT oid FROM types)
            UNION ALL
            SELECT 'pg_type'::regclass, oid FROM types
        ) src
        JOIN pg_depend d ON d.classid = src.classid AND d.objid = src.oid
        WHERE d.refclassid IN ('pg_proc'::regclass, 'pg_collation'::regclass, 'pg_operator'::regclass)
    ), operators AS (
        SELECT o.oid, o.oprcode
        FROM expression_deps d JOIN pg_operator o ON o.oid = d.refobjid
        WHERE d.refclassid = 'pg_operator'::regclass AND o.oprnamespace <> 'pg_catalog'::regnamespace
    )
    SELECT 'table' AS object, 'registration' AS property,
           CASE WHEN c.oid IS NULL THEN 'missing table'
                WHEN m.relid IS NULL THEN 'not registered'
                ELSE 'registered' END AS value
    UNION ALL
    SELECT 'table', 'replica identity',
           CASE c.relreplident WHEN 'd' THEN 'default' WHEN 'n' THEN 'nothing'
                WHEN 'f' THEN 'full' WHEN 'i' THEN 'index' END
    UNION ALL
    SELECT 'table', 'comment', obj_description(c.oid, 'pg_class')
    UNION ALL
    SELECT 'table', 'column order', string_agg(quote_ident(attname), ', ' ORDER BY attnum)
    FROM attrs
    UNION ALL
    SELECT 'column ' || quote_ident(a.attname), p.key, p.val
    FROM attrs a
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
        ('comment', col_description(a.attrelid, a.attnum)),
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
    UNION ALL
    SELECT 'type ' || ty.oid::regtype::text, p.key, p.val
    FROM pg_type ty
    LEFT JOIN pg_range r ON r.rngtypid = ty.oid
    CROSS JOIN LATERAL (VALUES
        ('range subtype', r.rngsubtype::regtype::text),
        ('range collation', nullif(r.rngcollation, 0)::regcollation::text),
        ('multirange element', (SELECT rngtypid::regtype::text FROM pg_range
             WHERE rngmultitypid = ty.oid)),
        ('domain base', CASE WHEN ty.typtype = 'd'
             THEN format_type(ty.typbasetype, ty.typtypmod) END),
        ('domain not null', CASE WHEN ty.typtype = 'd' THEN ty.typnotnull::text END),
        ('domain collation', CASE WHEN ty.typtype = 'd'
             THEN nullif(ty.typcollation, 0)::regcollation::text END),
        ('domain default', pg_get_expr(ty.typdefaultbin, 0)),
        ('domain constraints', (SELECT jsonb_agg(pg_get_constraintdef(oid)
             ORDER BY conname)::text FROM pg_constraint WHERE contypid = ty.oid)),
        ('labels', (SELECT jsonb_agg(enumlabel ORDER BY enumsortorder)::text
             FROM pg_enum WHERE enumtypid = ty.oid)),
        ('fields', (SELECT jsonb_agg(jsonb_build_array(attname, format_type(atttypid, atttypmod),
             nullif(attcollation, 0)::regcollation::text) ORDER BY attnum)::text
             FROM pg_attribute WHERE attrelid = ty.typrelid AND attnum > 0 AND NOT attisdropped))
    ) p(key, val)
    WHERE ty.oid IN (SELECT oid FROM types) AND ty.typtype IN ('d', 'e', 'c', 'r', 'm')
    UNION ALL
    SELECT 'collation ' || co.oid::regcollation::text, 'definition',
           jsonb_build_object('provider', coalesce(db.datlocprovider, co.collprovider),
               'locale', coalesce(db.datlocale, co.colllocale, db.datcollate, co.collcollate),
               'ctype', coalesce(db.datctype, co.collctype),
               'deterministic', co.collisdeterministic, 'rules', co.collicurules,
               'recorded', coalesce(db.datcollversion, co.collversion),
               'actual', pg_collation_actual_version(co.oid))::text
    FROM pg_collation co
    LEFT JOIN pg_database db ON co.collprovider = 'd' AND db.datname = current_database()
    WHERE co.oid IN (
        SELECT attcollation FROM attrs
        UNION ALL
        SELECT refobjid FROM expression_deps WHERE refclassid = 'pg_collation'::regclass
        UNION ALL
        SELECT rngcollation FROM pg_range WHERE rngtypid IN (SELECT oid FROM types)
        UNION ALL
        SELECT typcollation FROM pg_type WHERE oid IN (SELECT oid FROM types) AND typtype = 'd'
        UNION ALL
        SELECT a.attcollation FROM pg_type ty JOIN pg_attribute a ON a.attrelid = ty.typrelid
        WHERE ty.oid IN (SELECT oid FROM types) AND ty.typtype = 'c'
          AND a.attnum > 0 AND NOT a.attisdropped
    )
    UNION ALL
    SELECT 'operator ' || oid::regoperator::text, 'function', oprcode::regprocedure::text
    FROM operators
    UNION ALL
    SELECT 'function ' || f.oid::regprocedure::text, 'definition', pg_get_functiondef(f.oid)
    FROM pg_proc f
    WHERE f.prokind = 'f' AND f.pronamespace <> 'pg_catalog'::regnamespace
      AND f.oid IN (
        SELECT refobjid FROM expression_deps WHERE refclassid = 'pg_proc'::regclass
        UNION ALL
        SELECT oprcode FROM operators
      )
    UNION ALL
    SELECT 'constraint ' || quote_ident(conname), p.key, p.val
    FROM pg_constraint con
    CROSS JOIN LATERAL (VALUES
        ('definition', pg_get_constraintdef(con.oid)),
        ('comment', obj_description(con.oid, 'pg_constraint'))
    ) p(key, val)
    WHERE conrelid = c.oid
    UNION ALL
    SELECT 'index ' || i.indexrelid::regclass::text, p.key, p.val
    FROM pg_index i
    CROSS JOIN LATERAL (VALUES
        ('definition', pg_get_indexdef(i.indexrelid)),
        ('comment', obj_description(i.indexrelid, 'pg_class')),
        ('valid', i.indisvalid::text),
        ('replica identity', i.indisreplident::text)
    ) p(key, val)
    WHERE i.indrelid = c.oid
) d
WHERE d.value IS NOT NULL
ORDER BY coalesce(t.relid::regclass::text, :'table') COLLATE "C",
         d.object COLLATE "C", d.property COLLATE "C";
COMMIT;
