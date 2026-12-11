-- =========================================================================================
-- ARCHIVO 1/10: mssql.master_files_db (SQL Server 10.00 -> 17.99 | DAILY | DATABASE-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'master_files_db',
    TRUE,
    TRUE,
    'MSSQL: Detalle diario de archivos físicos por base de datos, espacio usado, disponible y autogrowth (DATABASE-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'master_files_db'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'db_name',                    'VARCHAR(255)'),
    (2,  'owner',                      'VARCHAR(255)'),
    (3,  'name_file',                  'VARCHAR(255)'),
    (4,  'size_file_mb',               'NUMERIC(20,2)'),
    (5,  'growth_mb',                  'NUMERIC(20,2)'),
    (6,  'maxsize',                    'VARCHAR(20)'),
    (7,  'space_used_mb',              'NUMERIC(20,2)'),
    (8,  'percentage_space_used',      'NUMERIC(20,2)'),
    (9,  'available_space_mb',         'NUMERIC(20,2)'),
    (10, 'percentage_available_space', 'NUMERIC(20,2)'),
    (11, 'physical_route',             'VARCHAR(500)'),
    (12, 'disk_drive',                 'VARCHAR(1)'),
    (13, 'type_file',                  'VARCHAR(3)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'master_files_db';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'master_files_db',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'master_files_db'),
    'master_files_db',
$q_mssql_mfdb$
        SELECT
        cast(DB_NAME() as varchar) AS 'db_name'
        ,a.name AS 'name_file'
        ,suser_sname(owner_sid) as owner
        ,CAST(CAST(a.size AS decimal(20,2)) * 8 / 1024 AS decimal(20,2)) AS 'size_file_mb'
        ,CAST(a.growth / 128.0 AS DECIMAL(20, 2)) AS 'growth_mb'
        ,CASE WHEN a.max_size = -1 THEN 'Unlimited' ELSE CAST(CAST(a.max_size * 8.0 / 1024 AS DECIMAL(20, 2)) as NVARCHAR(20)) + ' MB' END AS maxsize
           ,CAST(CAST(FILEPROPERTY(a.name, 'SpaceUsed') AS DECIMAL(20, 2))  * 8 / 1024 AS DECIMAL(20, 2))  AS 'space_used_mb'
           ,CAST( ( CAST(CAST(FILEPROPERTY(a.name, 'SpaceUsed') AS DECIMAL(20, 2))  * 8 / 1024 AS DECIMAL(20, 2))) * 100 / CAST(CAST(a.size AS decimal(20,2)) * 8 / 1024 AS decimal(20,2))  AS DECIMAL(20, 2))  as 'percentage_space_used'
           ,CAST(CAST(a.size AS decimal(20,2)) * 8 / 1024 AS decimal(20,2)) -  CAST(CAST(FILEPROPERTY(a.name, 'SpaceUsed') AS DECIMAL(20, 2))  * 8 / 1024 AS DECIMAL(20, 2))  as 'available_space_mb'
        ,100.00 - (CAST( ( CAST(CAST(FILEPROPERTY(a.name, 'SpaceUsed') AS DECIMAL(20, 2))  * 8 / 1024 AS DECIMAL(20, 2))) * 100 / CAST(CAST(a.size AS decimal(20,2)) * 8 / 1024 AS decimal(20,2))  AS DECIMAL(20, 2))) as 'percentage_available_space'
        ,b.physical_name AS 'physical_route'
        ,LEFT(b.physical_name, 1) as  disk_drive
        ,UPPER(RIGHT(b.physical_name, 3)) AS 'type_file'
        FROM sys.database_files a
        LEFT JOIN sys.master_files  as b on a.file_id = b.file_id AND DB_ID() = b.database_id    -- a.name = b.name
        LEFT JOIN sys.databases as z  on  b.database_id  = z.database_id
$q_mssql_mfdb$,
    'DATABASE',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Espacio usado y disponible por archivo de base de datos (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'master_files_db'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: master_files_db (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'master_files_db';