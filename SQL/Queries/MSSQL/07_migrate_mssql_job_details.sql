-- =========================================================================================
-- ARCHIVO 7/10: mssql.job_details (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'job_details',
    TRUE,
    TRUE,
    'MSSQL: Inventario diario detallado de pasos, comandos y programación de SQL Server Agent Jobs (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'job_details'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'server',        'VARCHAR(300)'),
    (2, 'jobname',       'VARCHAR(250)'),
    (3, 'schedulename',  'VARCHAR(250)'),
    (4, 'command',       'TEXT'),
    (5, 'enabled',       'VARCHAR(50)'),
    (6, 'frequency',     'VARCHAR(50)'),
    (7, 'interval',      'VARCHAR(50)'),
    (8, 'time',          'VARCHAR(250)'),
    (9, 'next_run_time', 'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'job_details';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'job_details',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'job_details'),
    'job_details',
$q_mssql_jobdet$
select
'server' = left(@@ServerName,20),
'jobname' = S.name,--left(S.name,90),
'schedulename' = left(ss.name,25),
a.command,
'enabled' = CASE (S.enabled)
WHEN 0 THEN 'No'
WHEN 1 THEN 'Yes'
ELSE '??'
END,
'frequency' = CASE(ss.freq_type)
WHEN 1 THEN 'Once'
WHEN 4 THEN 'Daily'
WHEN 8 THEN
(case when (ss.freq_recurrence_factor > 1)
then 'Every ' + convert(varchar(3),ss.freq_recurrence_factor) + ' Weeks' else 'Weekly' end)
WHEN 16 THEN
(case when (ss.freq_recurrence_factor > 1)
then 'Every ' + convert(varchar(3),ss.freq_recurrence_factor) + ' Months' else 'Monthly' end)
WHEN 32 THEN 'Every ' + convert(varchar(3),ss.freq_recurrence_factor) + ' Months' -- RELATIVE
WHEN 64 THEN 'SQL Startup'
WHEN 128 THEN 'SQL Idle'
ELSE '??'
END,
'interval' = CASE
WHEN (freq_type = 1) then 'One time only'
WHEN (freq_type = 4 and freq_interval = 1) then 'Every Day'
WHEN (freq_type = 4 and freq_interval > 1) then 'Every ' + convert(varchar(10),freq_interval) + ' Days'
WHEN (freq_type = 8) then (select 'Weekly Schedule' = D1+ D2+D3+D4+D5+D6+D7
from (select ss.schedule_id,
freq_interval,
'D1' = CASE WHEN (freq_interval & 1 <> 0) then 'Sun ' ELSE '' END,
'D2' = CASE WHEN (freq_interval & 2 <> 0) then 'Mon ' ELSE '' END,
'D3' = CASE WHEN (freq_interval & 4 <> 0) then 'Tue ' ELSE '' END,
'D4' = CASE WHEN (freq_interval & 8 <> 0) then 'Wed ' ELSE '' END,
'D5' = CASE WHEN (freq_interval & 16 <> 0) then 'Thu ' ELSE '' END,
'D6' = CASE WHEN (freq_interval & 32 <> 0) then 'Fri ' ELSE '' END,
'D7' = CASE WHEN (freq_interval & 64 <> 0) then 'Sat ' ELSE '' END
from msdb..sysschedules ss
where freq_type = 8
) as F
where schedule_id = sj.schedule_id
)
WHEN (freq_type = 16) then 'Day ' + convert(varchar(2),freq_interval)
WHEN (freq_type = 32) then (select freq_rel + WDAY
from (select ss.schedule_id,
'freq_rel' = CASE(freq_relative_interval)
WHEN 1 then 'First'
WHEN 2 then 'Second'
WHEN 4 then 'Third'
WHEN 8 then 'Fourth'
WHEN 16 then 'Last'
ELSE '??'
END,
'WDAY' = CASE (freq_interval)
WHEN 1 then ' Sun'
WHEN 2 then ' Mon'
WHEN 3 then ' Tue'
WHEN 4 then ' Wed'
WHEN 5 then ' Thu'
WHEN 6 then ' Fri'
WHEN 7 then ' Sat'
WHEN 8 then ' Day'
WHEN 9 then ' Weekday'
WHEN 10 then ' Weekend'
ELSE '??'
END
from msdb..sysschedules ss
where ss.freq_type = 32
) as WS
where WS.schedule_id =ss.schedule_id
)
END,
'time' = CASE (freq_subday_type)
WHEN 1 then left(stuff((stuff((replicate('0', 6 - len(ss.active_start_time )))+ convert(varchar(6),ss.active_start_time),3,0,':')),6,0,':'),8)
WHEN 2 then 'Every ' + convert(varchar(10),freq_subday_interval) + ' seconds'
WHEN 4 then 'Every ' + convert(varchar(10),freq_subday_interval) + ' minutes'
WHEN 8 then 'Every ' + convert(varchar(10),freq_subday_interval) + ' hours'
ELSE '??'
END COLLATE Latin1_General_CS_AI,

'next_run_time' = CASE sj.next_run_date
WHEN 0 THEN null
ELSE convert(char(10), convert(datetime, convert(char(8),sj.next_run_date)),120) + ' ' + left(stuff((stuff((replicate('0', 6 - len(next_run_time)))+ convert(varchar(6),next_run_time),3,0,':')),6,0,':'),8)
END

from msdb.dbo.sysjobschedules sj
inner join msdb.dbo.sysjobsteps a on a.job_id = sj.job_id
join msdb.dbo.sysjobs S on S.job_id = sj.job_id
join msdb.dbo.sysschedules ss on ss.schedule_id = sj.schedule_id
order by S.name;
$q_mssql_jobdet$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Detalle diario de pasos y schedules de Jobs (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'job_details'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: job_details (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'job_details';