/*
 * Copyright (c) 2019-2026. Ivan Vakhrushev and others.
 * https://github.com/mfvanek/pg-index-health-sql
 *
 * Licensed under the Apache License 2.0
 */

-- Finds partitioned tables that have no partitions at all.
-- Any insert into such a table fails with the error "no partition of relation ... found for row".
-- This usually happens when a migration creates the parent table, but the partitions were supposed
-- to be created by an external process (pg_partman, a cron job, application code)
-- that didn't run or wasn't configured in this environment.
--
-- Child partitions are intentionally included (there is no "not pc.relispartition" filter):
-- with sub-partitioning, an intermediate partition is itself a partitioned table.
-- If it has no partitions of its own, inserts fail only for part of the partition key range.
-- Each level of a multi-level partition hierarchy is checked independently;
-- only the deepest empty partitioned table is reported.
--
-- See https://www.postgresql.org/docs/current/ddl-partitioning.html
select
    pc.oid::regclass::text as table_name,
    pg_table_size(pc.oid) as table_size
from
    pg_catalog.pg_class pc
    inner join pg_catalog.pg_namespace nsp on nsp.oid = pc.relnamespace
where
    pc.relkind = 'p' and
    not exists (
        select 1
        from pg_catalog.pg_inherits i
        where i.inhparent = pc.oid
    ) and
    nsp.nspname = :schema_name_param::text
order by table_name;
