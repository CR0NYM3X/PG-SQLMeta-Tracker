-- =========================================================================================
-- ARCHIVO 10/10: mssql.sizes_disks (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'sizes_disks',
    TRUE,
    TRUE,
    'MSSQL: Monitoreo diario de capacidad, espacio usado y disponible de volúmenes físicos en GB (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'sizes_disks'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'disco',                 'VARCHAR(2)'),
    (2, 'porcentaje_usado',      'NUMERIC(20,2)'),
    (3, 'total_gb',              'INTEGER'),
    (4, 'usado_gb',              'INTEGER'),
    (5, 'disponible_gb',         'INTEGER'),
    (6, 'porcentaje_disponible', 'NUMERIC(20,2)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'sizes_disks';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'sizes_disks',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'sizes_disks'),
    'sizes_disks',
$q_mssql_disks$
         select DISTINCT
        SUBSTRING(volume_mount_point, 1, 1) AS disco
        ,CAST(100.0 - ISNULL(ROUND(available_bytes / CAST(ISNULL(total_bytes, 0) AS FLOAT) * 100, 2), 0) AS DECIMAL(30,2)) as porcentaje_usado
        ,total_bytes/1024/1024/1024 AS total_gb
        ,total_bytes/1024/1024/1024 - available_bytes/1024/1024/1024 AS usado_gb
        ,available_bytes/1024/1024/1024 AS disponible_gb
        ,ISNULL(ROUND(available_bytes / CAST(ISNULL(total_bytes, 0) AS FLOAT) * 100, 2), 0) as porcentaje_disponible
         from sys.master_files AS f
        CROSS APPLY
         sys.dm_os_volume_stats(f.database_id, f.file_id)
         INNER JOIN sys.sysaltfiles af ON f.database_id = af.dbid
        order by porcentaje_usado desc;
$q_mssql_disks$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Monitoreo diario de capacidad y espacio libre de volúmenes físicos (fun_daily_task)'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET id_target_table     = EXCLUDED.id_target_table,
    query               = EXCLUDED.query,
    lvl_exec            = EXCLUDED.lvl_exec,
    fetch_batch_size    = EXCLUDED.fetch_batch_size,
    fetch_delay_ms      = EXCLUDED.fetch_delay_ms,
    process_timeout_sec = EXCLUDED.process_timeout_sec,
    description         = EXCLUDED.description,
    is_active           = TRUE;

DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query FROM fdw.cat_queries q JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'sizes_disks'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: sizes_disks (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'sizes_disks';