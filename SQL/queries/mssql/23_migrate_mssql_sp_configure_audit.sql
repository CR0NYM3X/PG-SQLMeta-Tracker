-- =========================================================================================
-- ARCHIVO 3/10: mssql.sp_configure_audit (SQL Server 7.00 -> 99.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'sp_configure_audit',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de cambios de configuración ejecutados vía sp_configure desde dbaaplicaciones (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'sp_configure_audit'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'event_time',                    'TIMESTAMP'),
    (2,  'action_id',                     'VARCHAR(4)'),
    (3,  'session_server_principal_name', 'VARCHAR(128)'),
    (4,  'server_principal_name',         'VARCHAR(128)'),
    (5,  'object_name',                   'VARCHAR(128)'),
    (6,  'database_name',                 'VARCHAR(256)'),
    (7,  'statement',                     'VARCHAR(4000)'),
    (8,  'application_name',              'VARCHAR(128)'),
    (9,  'client_ip',                     'VARCHAR(128)'),
    (10, 'host_name',                     'VARCHAR(128)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'sp_configure_audit';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'sp_configure_audit',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'sp_configure_audit'),
    'mssql_sp_configure_audit',
$q_mssql_spcfg$
SELECT CONVERT(VARCHAR(26), event_time, 121) AS event_time,action_id,session_server_principal_name,server_principal_name,object_name,database_name,statement,application_name,client_ip,host_name FROM dbaaplicaciones.[dbo].sp_configure_audit WHERE event_time >= CAST(GETDATE() AS DATE);-- aqui va el codigo nuevo
$q_mssql_spcfg$,
    'SERVER',
    0,
    0,
    NULL,
    7.00,
    99.99,
    'MSSQL: Auditoría diaria de cambios sp_configure en dbaaplicaciones.dbo.sp_configure_audit (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_sp_configure_audit'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: mssql_sp_configure_audit (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_sp_configure_audit';