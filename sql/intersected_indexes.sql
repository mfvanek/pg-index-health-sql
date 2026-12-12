/*
 * Copyright (c) 2019-2026. Ivan Vakhrushev and others.
 * https://github.com/mfvanek/pg-index-health-sql
 *
 * Licensed under the Apache License 2.0
 */

-- Finds indexes with overlapping sets of columns.
-- For example, (A) and (A+B) and (A+B+C).
-- Some of these indexes can usually be safely deleted.
--
-- Looks for pairs of indexes of the same type and with the same predicate on the same table, where either
--   - the key columns of the shorter index are a leading prefix of the key columns of the longer index,
--     and the longer index has all columns of the shorter one from the include clause (as key or include columns), or
--   - the key columns are the same, and the longer index includes all columns of the shorter one from the include clause and more.
-- Key columns are compared together with their operator classes, collations and sort orders:
-- for example, (email text_pattern_ops) is not covered by (email, created_at).
--
-- Returns one row per pair: the index that can be dropped and the index that makes it redundant,
-- each with all its key columns in their original order ("name,not_null,type"):
--   - usually the shorter index can be dropped, since the longer one serves all its lookups;
--   - if the shorter index is unique (for example, a primary key), it cannot be dropped,
--     and the longer index is the redundant one: a lookup by the unique columns returns at most one row anyway.
-- For an expression, its text is returned as the column name, the type of its result as the column type,
-- and not_null is always false.
-- Only key columns are returned: columns from the include clause are not used for searching.
-- Invalid indexes are not checked: they are reported by the invalid_indexes check.
-- Skipped cases:
--   - both indexes are unique without expressions and predicates, and the key columns of the shorter one
--     are a leading prefix: the unique_indexes_containing_another_unique_key check decides about them;
--   - the index that would be dropped backs an exclusion constraint, is referenced by a foreign key
--     or is the replica identity of the table;
--   - both indexes are unique, and the longer one is "nulls not distinct" while the shorter one is not,
--     or the longer one is immediate while the shorter one is deferrable (it adds a guarantee).
-- noqa: disable=ST05,ST06
with
    index_info as (
        select
            pi.indrelid,
            pi.indexrelid,
            pi.indisunique,
            pi.indisexclusion,
            pi.indisreplident,
            pi.indimmediate,
            pi.indnullsnotdistinct,
            pc.relam,
            pi.indrelid::regclass::text as table_name,
            pi.indexrelid::regclass::text as index_name,
            /* key columns in index order: a column or an expression */
            /* (expressions are stored in indkey as 0, so indkey alone cannot be compared) */
            array(
                select
                    /* an expression has no table column */
                    coalesce(quote_ident(col.attname), pg_get_indexdef(pi.indexrelid, k.pos, true)) || ',' ||
                    coalesce(col.attnotnull, false)::text || ',' ||
                    coalesce(col.atttypid, icol.atttypid)::regtype::text
                from
                    generate_series(1, pi.indnkeyatts) k(pos)
                    inner join pg_catalog.pg_attribute icol on icol.attrelid = pi.indexrelid and icol.attnum = k.pos
                    left join pg_catalog.pg_attribute col on col.attrelid = pi.indrelid and col.attnum = pi.indkey[k.pos - 1]
                order by k.pos
            ) as columns,
            /* key columns for comparison: a column or an expression with its operator class, collation and sort order */
            array(
                select
                    pg_get_indexdef(pi.indexrelid, k.pos, true) || ' ' || pi.indclass[k.pos - 1]::text || ' ' ||
                    pi.indcollation[k.pos - 1]::text || ' ' || pi.indoption[k.pos - 1]::text
                from generate_series(1, pi.indnkeyatts) k(pos)
                order by k.pos
            ) as key_defs,
            pi.indkey::int2[] as all_cols, /* key and include columns */
            (pi.indkey::int2[])[pi.indnkeyatts:pi.indnatts - 1] as include_cols, /* columns from the include clause */
            pi.indexprs is null and pi.indpred is null as is_plain,
            coalesce(pg_get_expr(pi.indpred, pi.indrelid, true), '') as pred,
            exists(
                select 1
                from pg_catalog.pg_constraint c
                where
                    c.contype = 'f' and
                    c.conindid = pi.indexrelid
            ) as is_referenced_by_fk
        from
            pg_catalog.pg_index pi
            inner join pg_catalog.pg_class pc on pc.oid = pi.indexrelid
            inner join pg_catalog.pg_namespace nsp on nsp.oid = pc.relnamespace
        where
            nsp.nspname = :schema_name_param::text and
            pi.indisvalid and
            not pc.relispartition
    ),

    index_pairs as (
        select
            /* the index that can be dropped: the shorter one, or the longer one if the shorter one is unique */
            case when s.indisunique then l.indexrelid else s.indexrelid end as redundant_indexrelid,
            /* the index that makes it redundant */
            case when s.indisunique then s.indexrelid else l.indexrelid end as covering_indexrelid
        from
            index_info s
            inner join index_info l
                on l.indrelid = s.indrelid and
                l.relam = s.relam and
                l.pred = s.pred and (
                    /* the key columns of s are a leading prefix of the key columns of l, */
                    /* and l has all columns of s from the include clause */
                    (
                        cardinality(s.key_defs) < cardinality(l.key_defs) and
                        l.key_defs[1:cardinality(s.key_defs)] = s.key_defs and
                        l.all_cols @> s.include_cols
                    ) or
                    /* the same key columns, and l includes all columns that s includes and more */
                    /* (completely identical indexes are reported by the duplicated_indexes check) */
                    (
                        l.key_defs = s.key_defs and
                        l.include_cols @> s.include_cols and
                        cardinality(l.include_cols) > cardinality(s.include_cols)
                    )
                )
        where
            /* both unique without expressions and predicates, with a strict prefix: */
            /* the unique_indexes_containing_another_unique_key check decides about them */
            not (
                s.indisunique and l.indisunique and s.is_plain and l.is_plain and
                cardinality(s.key_defs) < cardinality(l.key_defs)
            ) and
            /* both unique: the longer index adds a guarantee that the shorter one does not give */
            not (
                s.indisunique and l.indisunique and (
                    (l.indnullsnotdistinct and not s.indnullsnotdistinct) or
                    (l.indimmediate and not s.indimmediate)
                )
            )
    )

select
    a.table_name,
    a.index_name,
    /* sizes are calculated only for the found indexes: pg_relation_size() locks the index */
    pg_relation_size(a.indexrelid) as index_size,
    a.columns,
    b.index_name as intersected_index_name,
    pg_relation_size(b.indexrelid) as intersected_index_size,
    b.columns as intersected_index_columns
from
    index_pairs p
    inner join index_info a on a.indexrelid = p.redundant_indexrelid
    inner join index_info b on b.indexrelid = p.covering_indexrelid
where
    /* the index that would be dropped is needed by a constraint or by logical replication */
    not a.indisexclusion and
    not a.is_referenced_by_fk and
    not a.indisreplident
order by a.table_name, a.index_name, b.index_name;
