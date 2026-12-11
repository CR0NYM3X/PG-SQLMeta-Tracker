-- =========================================================================================
-- ARCHIVO 9/10: mssql.registroauditoriajobs (SQL Server 8.00 -> 99.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'registroauditoriajobs',
    TRUE,
    TRUE,
    'MSSQL: Extracción diaria de eventos de auditoría DDL/DML en dbaaplicaciones.dbo.RegistroAuditoriaJobs (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'registroauditoriajobs'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'fechaevento',        'TIMESTAMP'),
    (2, 'instanciaservidor',  'VARCHAR(128)'),
    (3, 'usuario',            'VARCHAR(128)'),
    (4, 'basedatos',          'VARCHAR(128)'),
    (5, 'objetoafectado',     'VARCHAR(128)'),
    (6, 'sentenciaejecutada', 'TEXT'),
    (7, 'archivoauditoria',   'VARCHAR(260)'),
    (8, 'offsetarchivo',      'BIGINT'),
    (9, 'fecharegistro',      'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'registroauditoriajobs';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'registroauditoriajobs',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'registroauditoriajobs'),
    'mssql_registroauditoriajobs',
$q_mssql_regaud$
SELECT CONVERT(VARCHAR(26), fechaevento, 121) AS fechaevento,instanciaservidor,usuario,basedatos,objetoafectado,sentenciaejecutada,archivoauditoria,offsetarchivo,CONVERT(VARCHAR(26), fecharegistro, 121) as fecharegistro from dbaaplicaciones.[dbo].RegistroAuditoriaJobs WHERE fecharegistro >= CAST(GETDATE() AS DATE);
$q_mssql_regaud$,
    'SERVER',
    0,
    0,
    NULL,
    8.00,
    99.99,
    'MSSQL: Extracción diaria de eventos en dbaaplicaciones.dbo.RegistroAuditoriaJobs (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_registroauditoriajobs'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: mssql_registroauditoriajobs (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mssql_registroauditoriajobs';