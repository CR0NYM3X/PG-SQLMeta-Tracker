-- =========================================================================================
-- ARCHIVO 7/10: mssql.syslogins (SQL Server 8.00 -> 20.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'syslogins',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de roles fijos a nivel de servidor (sysadmin, securityadmin, etc.) en sys.syslogins (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'syslogins'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'name',          'VARCHAR(128)'),
    (2,  'loginname',     'VARCHAR(128)'),
    (3,  'sid',           'BYTEA'),
    (4,  'dbname',        'VARCHAR(128)'),
    (5,  'language',      'VARCHAR(128)'),
    (6,  'status',        'INTEGER'),
    (7,  'denylogin',     'BOOLEAN'),
    (8,  'hasaccess',     'BOOLEAN'),
    (9,  'createdate',    'TIMESTAMP'),
    (10, 'updatedate',    'TIMESTAMP'),
    (11, 'accdate',       'TIMESTAMP'),
    (12, 'totcpu',        'INTEGER'),
    (13, 'totio',         'INTEGER'),
    (14, 'spacelimit',    'INTEGER'),
    (15, 'timelimit',     'INTEGER'),
    (16, 'resultlimit',   'INTEGER'),
    (17, 'isntname',      'BOOLEAN'),
    (18, 'isntgroup',     'BOOLEAN'),
    (19, 'isntuser',      'BOOLEAN'),
    (20, 'sysadmin',      'BOOLEAN'),
    (21, 'securityadmin', 'BOOLEAN'),
    (22, 'serveradmin',   'BOOLEAN'),
    (23, 'setupadmin',    'BOOLEAN'),
    (24, 'processadmin',  'BOOLEAN'),
    (25, 'diskadmin',     'BOOLEAN'),
    (26, 'dbcreator',     'BOOLEAN'),
    (27, 'bulkadmin',     'BOOLEAN')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'syslogins';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'syslogins',
    p_verbose       => false
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'syslogins'),
    'mssql_syslogins',
$q_mssql_syslogins$
SELECT
name,
loginname,
sid,
dbname,
language,
status,
denylogin,
hasaccess,
createdate,
updatedate,
accdate,
totcpu,
totio,
spacelimit,
timelimit,
resultlimit,
isntname,
isntgroup,
isntuser,
sysadmin,
securityadmin,
serveradmin,
setupadmin,
processadmin,
diskadmin,
dbcreator,
bulkadmin
FROM sys.syslogins;
$q_mssql_syslogins$,
    'SERVER',
    0,
    0,
    NULL,
    8.00,
    20.99,
    'MSSQL: Auditoría diaria de privilegios de servidor en sys.syslogins (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_syslogins'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: mssql_syslogins (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_syslogins';