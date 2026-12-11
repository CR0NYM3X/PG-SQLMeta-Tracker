-- =========================================================================================
-- ARCHIVO 9/10: mssql.mant_mssql (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'mant_mssql',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de ejecución de jobs de mantenimiento UpS% / ReO% en las últimas 24h (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'mant_mssql'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'nom_servidor',    'VARCHAR'),
    (2,  'nombre_manto',    'VARCHAR'),
    (3,  'step_name',       'VARCHAR'),
    (4,  'basededatos',     'VARCHAR'),
    (5,  'resultado',       'VARCHAR'),
    (6,  'horainicio',      'TIMESTAMP'),
    (7,  'horafin',         'TIMESTAMP'),
    (8,  'durationseconds', 'INTEGER'),
    (9,  'duration',        'TIME'),
    (10, 'hora',            'INTEGER'),
    (11, 'minutos',         'INTEGER'),
    (12, 'segundos',        'INTEGER')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'mant_mssql';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'mant_mssql',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'mant_mssql'),
    'mant_mssql',
$q_mssql_mant$
SELECT
    @@SERVERNAME AS nom_servidor,
    sj.name AS nombre_manto ,
    sh.step_name as step_name ,
    st.database_name as basededatos ,
    CASE
        WHEN sh.run_status=1 THEN 'EXITOSO'
        ELSE 'FALLIDO'
        END AS resultado,
    shp.HoraInicio as horainicio,
    DATEADD(SECOND, shp.DurationSeconds, shp.HoraInicio) AS horafin,
    shp.DurationSeconds as durationseconds,
    CASE
        WHEN sh.run_duration > 235959
            THEN CAST((CAST(LEFT(CAST(sh.run_duration AS VARCHAR),
                LEN(CAST(sh.run_duration AS VARCHAR)) - 4) AS INT) / 24) AS VARCHAR)
                    + '.' + RIGHT('00' + CAST(CAST(LEFT(CAST(sh.run_duration AS VARCHAR),
                LEN(CAST(sh.run_duration AS VARCHAR)) - 4) AS INT) % 24 AS VARCHAR), 2)
                    + ':' + STUFF(CAST(RIGHT(CAST(sh.run_duration AS VARCHAR), 4) AS VARCHAR(6)), 3, 0, ':')
        ELSE STUFF(STUFF(RIGHT(REPLICATE('0', 6) + CAST(sh.run_duration AS VARCHAR(6)), 6), 3, 0, ':'), 6, 0, ':')
        END AS [duration],
        (sh.run_duration / 10000) as hora,
        ((sh.run_duration % 10000) / 100) as minutos,
        (sh.run_duration % 100) as segundos
FROM msdb.dbo.sysjobs sj
INNER JOIN msdb.dbo.sysjobhistory sh ON sj.job_id = sh.job_id
CROSS APPLY (SELECT DATETIMEFROMPARTS(sh.run_date / 10000, -- years
        sh.run_date % 10000 / 100, -- months
        sh.run_date % 100, -- days
        sh.run_time / 10000, -- hours
        sh.run_time % 10000 / 100, -- minutes
        sh.run_time % 100, -- seconds
        0 -- milliseconds
    ) AS HoraInicio,
    (sh.run_duration / 10000) * 3600 -- convert hours to seconds, can be greater than 24
    + ((sh.run_duration % 10000) / 100) * 60 -- convert minutes to seconds
    + (sh.run_duration % 100) AS DurationSeconds
    where sh.run_date>=convert(INT,FORMAT(DATEADD(day,-1,getdate()),'yyyyMMdd'))
) AS shp
inner join msdb.dbo.sysjobsteps st on st.job_id=sj.job_id and st.step_id=sh.step_id
where sj.name like 'UpS%'
or sj.name LIKE 'ReO%'
and sj.enabled=1
order by HoraInicio desc
$q_mssql_mant$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Bitácora diaria de jobs de mantenimiento UpS/ReO (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mant_mssql'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: mant_mssql (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'mant_mssql';