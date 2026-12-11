/*
 * Copyright (c) 2019-2026. Ivan Vakhrushev and others.
 * https://github.com/mfvanek/pg-index-health-sql
 *
 * Licensed under the Apache License 2.0
 */

-- Finds unique indexes and unique constraints whose key columns are a strict superset
-- of the key columns of the primary key or another unique index on the same table.
-- For example, primary key (id) and unique (id, status) or unique (status, id).
-- Such uniqueness adds no guarantee: if id is already unique, then (id, status) is unique as well.
-- Usually it means that either the wrong set of columns was made unique (a real integrity gap),
-- or the index is needed only for lookups and the unique flag misleads readers of the schema.
--
-- Unlike the intersected_indexes check, the order of columns does not matter here.
--
-- Returns one row per pair: the redundant unique index and the unique key contained in it,
-- each with all its key columns in their original order ("name,not_null,type").
-- Only key columns are compared and returned: columns from the include clause are not part of the uniqueness.
-- Indexes with expressions or predicates and invalid indexes are not checked.
-- Skipped cases:
--   - the index is referenced by a foreign key (a composite foreign key requires a unique index on exactly its columns);
--   - the index is the replica identity of the table (logical replication needs it);
--   - the index is declared as "nulls not distinct" and the contained one is not (it adds a guarantee for rows with nulls);
--   - the index is immediate and the contained one is deferrable (it checks uniqueness per statement
--     and can be used by "insert ... on conflict", while a deferrable constraint cannot).
-- noqa: disable=ST06
with
    unique_indexes as (
        select
            pi.indrelid,
            pi.indexrelid,
            pi.indnullsnotdistinct,
            pi.indimmediate,
            pi.indisreplident,
            pi.indrelid::regclass::text as table_name,
            pi.indexrelid::regclass::text as index_name,
            /* only key columns: columns from the include clause (positions from indnkeyatts on) are not part of the uniqueness */
            (pi.indkey::int2[])[0:pi.indnkeyatts - 1] as key_cols,
            array_agg(quote_ident(col.attname) || ',' || col.attnotnull::text || ',' || col.atttypid::regtype::text order by u.attposition) as columns
        from
            pg_catalog.pg_index pi
            inner join pg_catalog.pg_class pc on pc.oid = pi.indexrelid
            inner join pg_catalog.pg_namespace nsp on nsp.oid = pc.relnamespace
            inner join unnest((pi.indkey::int2[])[0:pi.indnkeyatts - 1]) with ordinality u(attnum, attposition) on true
            inner join pg_catalog.pg_attribute col on col.attrelid = pi.indrelid and col.attnum = u.attnum
        where
            nsp.nspname = :schema_name_param::text and
            pi.indisunique and
            pi.indisvalid and
            pi.indexprs is null and
            pi.indpred is null and
            not pc.relispartition
        group by pi.indrelid, pi.indexrelid
    )

select
    a.table_name,
    a.index_name,
    /* sizes are calculated only for the found indexes: pg_relation_size() locks the index */
    pg_relation_size(a.indexrelid) as index_size,
    a.columns,
    b.index_name as contained_index_name,
    pg_relation_size(b.indexrelid) as contained_index_size,
    b.columns as contained_index_columns
from
    unique_indexes a
    inner join unique_indexes b
        on b.indrelid = a.indrelid and
        a.key_cols @> b.key_cols and /* the key columns of a contain all key columns of b, in any order */
        cardinality(a.key_cols) > cardinality(b.key_cols) /* strict superset: indexes with equal sets of columns are not reported */
where
    /* logical replication uses the replica identity index, so it is needed */
    not a.indisreplident and
    /* "nulls not distinct" adds a guarantee for rows with nulls that the contained unique key does not give */
    not (a.indnullsnotdistinct and not b.indnullsnotdistinct) and
    /* an immediate index checks uniqueness per statement and can be an "on conflict" arbiter; a deferrable one cannot */
    not (a.indimmediate and not b.indimmediate) and
    /* a composite foreign key can reference only a unique index on exactly its columns, so the index is needed */
    not exists (
        select 1
        from pg_catalog.pg_constraint c
        where
            c.contype = 'f' and
            c.conindid = a.indexrelid
    )
order by a.table_name, a.index_name, b.index_name;
