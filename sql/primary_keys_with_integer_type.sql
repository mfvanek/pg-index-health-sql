/*
 * Copyright (c) 2019-2026. Ivan Vakhrushev and others.
 * https://github.com/mfvanek/pg-index-health-sql
 *
 * Licensed under the Apache License 2.0
 */

-- Finds single-column primary keys of smallint/integer type whose values are generated
-- (identity column or default value taken from a sequence via nextval).
-- Such primary keys should use bigint instead.
--
-- When the integer range (2,147,483,647) is exhausted, inserts into the table stop working.
-- Migrating a large table to bigint requires a full table rewrite
-- and changing the type of every column in referencing foreign keys.
-- The sequence_overflow check only fires when a sequence is already close to its limit,
-- while this check detects the problem at design time.
-- Due to tuple alignment, using integer instead of bigint often saves no space at all.
--
-- Primary keys without generated values (e.g. small dictionaries with manually assigned ids) are ignored.
-- Serial primary keys are also reported by primary_keys_with_serial_types (it is a different problem).
--
-- See https://squawkhq.com/docs/prefer-bigint-over-int
-- and https://squawkhq.com/docs/prefer-bigint-over-smallint
with
    pk_columns as (
        select
            pc.oid as table_oid,
            col.attnum as column_num,
            col.attname,
            col.attnotnull,
            col.atttypid,
            col.attidentity
        from
            pg_catalog.pg_class pc
            inner join pg_catalog.pg_namespace nsp on nsp.oid = pc.relnamespace
            inner join pg_catalog.pg_constraint c on c.conrelid = pc.oid
            inner join pg_catalog.pg_attribute col on col.attrelid = pc.oid and col.attnum = c.conkey[1]
        where
            pc.relkind in ('r', 'p') and /* regular and partitioned tables */
            not pc.relispartition and
            c.contype = 'p' and /* primary keys */
            cardinality(c.conkey) = 1 and /* single column */
            col.attnum > 0 and /* to filter out system columns */
            not col.attisdropped and
            col.atttypid = any('{int2,int4}'::regtype[]) and
            nsp.nspname = :schema_name_param::text
    )

select
    pk.table_oid::regclass::text as table_name,
    pk.attnotnull as column_not_null,
    pk.atttypid::regtype::text as column_type,
    quote_ident(pk.attname) as column_name
from pk_columns pk
where
    pk.attidentity in ('a', 'd') or /* generated always/by default as identity */
    exists (
        select 1
        from
            pg_catalog.pg_attrdef ad
            inner join pg_catalog.pg_depend dep on dep.classid = 'pg_catalog.pg_attrdef'::regclass and dep.objid = ad.oid
            inner join pg_catalog.pg_class seq on seq.oid = dep.refobjid
        where
            ad.adrelid = pk.table_oid and
            ad.adnum = pk.column_num and
            dep.refclassid = 'pg_catalog.pg_class'::regclass and
            seq.relkind = 'S' /* default value depends on a sequence, e.g. serial or nextval('seq') */
    )
order by table_name, column_name;
