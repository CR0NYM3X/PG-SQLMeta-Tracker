-- =========================================================================================
-- ARCHIVO 3/10: mssql.auditinfo_activeusers (SQL Server 8.00 -> 18.99 | DAILY | DATABASE-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'auditinfo_activeusers',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de usuarios activos y conexiones registradas en AuditInfo_ActiveUsers (DATABASE-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'auditinfo_activeusers'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'fecha',            'VARCHAR(100)'),
    (2, 'hostname',         'VARCHAR'),
    (3, 'loginname',        'VARCHAR'),
    (4, 'cantidadlogins',   'INTEGER'),
    (5, 'application_name', 'VARCHAR(500)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'auditinfo_activeusers';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'auditinfo_activeusers',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'auditinfo_activeusers'),
    'mssql_auditinfo_activeusers',
$q_mssql_actusr$
SELECT
    Fecha AS fecha,
    Hostname AS hostname,
    LoginName AS loginname,
    CantidadLogins AS cantidadlogins,
    application_name
FROM [dbo].[AuditInfo_ActiveUsers]
WHERE
   Fecha >= CAST(DATEADD(day, -1, GETDATE()) AS DATE)
   AND Fecha < CAST(GETDATE() AS DATE) AND
   LoginName NOT LIKE '9%'
  AND LoginName NOT LIKE 'COPPEL\%'
  AND LoginName NOT LIKE 'hermes%'
  AND LoginName NOT LIKE 'aladd%'
  AND LoginName NOT LIKE 'sysappdy%'
  AND LoginName NOT LIKE 'NT%'
  AND LoginName NOT LIKE 'sysdatadog%'
ORDER BY Fecha DESC;
$q_mssql_actusr$,
    'DATABASE',
    0,
    0,
    NULL,
    8.00,
    18.99,
    'MSSQL: Auditoría diaria de inicios de sesión activos en AuditInfo_ActiveUsers (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_auditinfo_activeusers'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: mssql_auditinfo_activeusers (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_auditinfo_activeusers';