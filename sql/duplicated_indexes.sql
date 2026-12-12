/*
 * Copyright (c) 2019-2026. Ivan Vakhrushev and others.
 * https://github.com/mfvanek/pg-index-health-sql
 *
 * Licensed under the Apache License 2.0
 */

-- Finds completely identical indexes.
--
-- Returns one row per pair of identical indexes,
-- each with all its key columns in their original order ("name,not_null,type").
-- index_name is the index that can be dropped, duplicate_index_name is the one to keep.
-- The index that is needed more is kept: a primary key first, then an index that backs a constraint,
-- is referenced by a foreign key or is the replica identity, then a unique index, then any other index.
-- If both indexes are needed equally, they are taken in name order.
-- Two unique indexes that differ in "nulls not distinct" or in deferrability are not reported:
-- each of them gives a guarantee that the other one does not give.
-- For an expression, its text is returned as the column name, the type of its result as the column type,
-- and not_null is always false.
-- Three or more identical indexes give a row for each pair of them.
-- Invalid indexes are not checked: they are reported by the invalid_indexes check.
-- noqa: disable=ST05,ST06
with
    index_info as (
        select
            pi.indrelid,
            pi.indexrelid,
            pi.indisunique,
            pi.indnullsnotdistinct,
            pi.indimmediate,
            pi.indrelid::regclass::text as table_name,
            pi.indexrelid::regclass::text as index_name,
            /* how much the index is needed: of two identical indexes, the one with the lower rank can be dropped */
            case
                when pi.indisprimary then 3
                /* the replica identity, or the index of a primary key, unique or exclusion constraint, or referenced by a foreign key */
                when pi.indisreplident or pi.indexrelid in (select c.conindid from pg_catalog.pg_constraint c) then 2
                when pi.indisunique then 1
                else 0
            end as keep_rank,
            (
                pc.relam::text || ' ' || pi.indclass::text || ' ' || pi.indkey::text || ' ' ||
                pi.indnkeyatts::text || ' ' || pi.indcollation::text || ' ' || pi.indoption::text || ' ' ||
                coalesce(pg_get_expr(pi.indexprs, pi.indrelid, true), '') || ' ' ||
                coalesce(pg_get_expr(pi.indpred, pi.indrelid, true), '')
            ) as grouping_key,
            /* only key columns: columns from the include clause are identical in identical indexes anyway */
            array(
                select
                    /* an expression is stored in indkey as 0 and has no table column */
                    coalesce(quote_ident(col.attname), pg_get_indexdef(pi.indexrelid, k.pos, true)) || ',' ||
                    coalesce(col.attnotnull, false)::text || ',' ||
                    coalesce(col.atttypid, icol.atttypid)::regtype::text
                from
                    generate_series(1, pi.indnkeyatts) k(pos)
                    inner join pg_catalog.pg_attribute icol on icol.attrelid = pi.indexrelid and icol.attnum = k.pos
                    left join pg_catalog.pg_attribute col on col.attrelid = pi.indrelid and col.attnum = pi.indkey[k.pos - 1]
                order by k.pos
            ) as columns
        from
            pg_catalog.pg_index pi
            inner join pg_catalog.pg_class pc on pc.oid = pi.indexrelid
            inner join pg_catalog.pg_namespace nsp on nsp.oid = pc.relnamespace
        where
            nsp.nspname = :schema_name_param::text and
            pi.indisvalid and
            not pc.relispartition
    )

select
    a.table_name,
    a.index_name,
    /* sizes are calculated only for the found indexes: pg_relation_size() locks the index */
    pg_relation_size(a.indexrelid) as index_size,
    a.columns,
    b.index_name as duplicate_index_name,
    pg_relation_size(b.indexrelid) as duplicate_index_size,
    b.columns as duplicate_index_columns
from
    index_info a
    inner join index_info b
        on b.indrelid = a.indrelid and
        b.grouping_key = a.grouping_key and
        /* a is the index that can be dropped: the one with the lower rank, or the first one by name if the ranks are equal */
        /* (each pair appears once) */
        (a.keep_rank, a.index_name) < (b.keep_rank, b.index_name)
where
    /* two unique indexes that differ in a guarantee: neither of them is redundant */
    not (
        a.indisunique and b.indisunique and (
            a.indnullsnotdistinct != b.indnullsnotdistinct or
            a.indimmediate != b.indimmediate
        )
    )
order by a.table_name, a.index_name, b.index_name;
