/*
 * Copyright (c) 2019-2026. Ivan Vakhrushev and others.
 * https://github.com/mfvanek/pg-index-health-sql
 *
 * Licensed under the Apache License 2.0
 */

-- Finds completely identical indexes.
--
-- Returns one row per pair of identical indexes (in name order),
-- each with all its key columns in their original order ("name,not_null,type").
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
            pi.indrelid::regclass::text as table_name,
            pi.indexrelid::regclass::text as index_name,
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
        b.index_name > a.index_name /* to prevent duplicated rows in output */
order by a.table_name, a.index_name, b.index_name;
