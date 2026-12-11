-- =========================================================================================
-- ARCHIVO 2/10: mssql.info_backup (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'info_backup',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de respaldos ejecutados en las últimas 24h desde msdb (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'info_backup'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'name_server',    'VARCHAR(255)'),
    (2, 'db',             'VARCHAR(255)'),
    (3, 'date_start',     'TIMESTAMP'),
    (4, 'date_finish',    'TIMESTAMP'),
    (5, 'type_backup',    'VARCHAR(255)'),
    (6, 'size',           'NUMERIC(20,4)'),
    (7, 'physical_route', 'VARCHAR(255)'),
    (8, 'name_backup',    'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'info_backup';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'info_backup',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'info_backup'),
    'info_backup',
$q_mssql_bkp$
        SELECT
        cast(SERVERPROPERTY('Servername') as varchar) AS name_server,
        msdb.dbo.backupset.database_name as db,
        msdb.dbo.backupset.backup_start_date date_start,
        msdb.dbo.backupset.backup_finish_date date_finish,
        CASE msdb..backupset.type
        WHEN 'D' THEN 'Database'
        WHEN 'L' THEN 'Log'
        When 'I' THEN 'Differential database'
        END AS type_backup,
        cast(msdb.dbo.backupset.backup_size/1024/1024/1024 as decimal(20,4)) as  size,
        msdb.dbo.backupmediafamily.physical_device_name physical_route,
        isnull(msdb.dbo.backupset.name, 'SN') AS name_backup
        FROM msdb.dbo.backupmediafamily
        INNER JOIN msdb.dbo.backupset ON msdb.dbo.backupmediafamily.media_set_id = msdb.dbo.backupset.media_set_id
        where cast(msdb.dbo.backupset.backup_start_date as date) = CAST(DATEADD(DAY, -1, GETDATE()) AS DATE)
        ORDER BY msdb.dbo.backupset.backup_finish_date desc;
$q_mssql_bkp$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Auditoría diaria de backups en msdb (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'info_backup'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: info_backup (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'info_backup';