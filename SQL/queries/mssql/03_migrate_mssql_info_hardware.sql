-- =========================================================================================
-- ARCHIVO 3/10: mssql.info_hardware (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'info_hardware',
    TRUE,
    TRUE,
    'MSSQL: Métricas diarias de CPU, RAM de SO vs SQL Server, NUMA y Page Life Expectancy (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'info_hardware'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'sqlserver_start_time',               'TIMESTAMP'),
    (2,  'cpu_count',                          'INTEGER'),
    (3,  'scheduler_count',                    'INTEGER'),
    (4,  'hyperthread_ratio',                  'INTEGER'),
    (5,  'physical_cpu_count',                 'INTEGER'),
    (6,  'cpu_sql',                            'NUMERIC(10,2)'),
    (7,  'total_memory_ram_os_mb',             'INTEGER'),
    (8,  'memory_used_os',                     'INTEGER'),
    (9,  'percentage_memory_used_os',          'INTEGER'),
    (10, 'percentage_available_memory_ram_os', 'INTEGER'),
    (11, 'available_memory_ram_os_mb',         'INTEGER'),
    (12, 'committed_memory_mb',                'INTEGER'),
    (13, 'max_workers_count',                  'INTEGER'),
    (14, 'affinity_type',                      'VARCHAR(255)'),
    (15, 'virtual_machine_type',               'VARCHAR(255)'),
    (16, 'soft_numa_configuration',            'VARCHAR(255)'),
    (17, 'total_sql_server_memory_mb',         'INTEGER'),
    (18, 'max_sql_server_memory_ram_mb',       'INTEGER'),
    (19, 'system_memory_state',                'VARCHAR(255)'),
    (20, 'page_life_expectancy',               'INTEGER')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'info_hardware';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'info_hardware',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'info_hardware'),
    'info_hardware',
$q_mssql_hw$
 select

     sqlserver_start_time,
      cpu_count,
   scheduler_count,
     hyperthread_ratio,
 cpu_count/hyperthread_ratio as [physical_cpu_count],
/* cast((SELECT    100 - x.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle/text())[1]', 'TINYINT')FROM (SELECT TOP(1) [timestamp], x = CONVERT(XML, record)
FROM sys.dm_os_ring_buffers
WHERE ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR' AND record LIKE '%%') t) as varchar) as cpu_total, */

cast((select (max(case when counter_name = 'cpu usage %' then t.cntr_value * 1. end) / max(case when counter_name = 'cpu usage % base' then t.cntr_value end) ) * 100
from (select top(2) cntr_value, counter_name
from sys.dm_os_performance_counters
where counter_name in ('CPU usage %', 'CPU usage % base') and instance_name = 'default' ) t) as decimal(18,2)) cpu_sql,

   (select total_physical_memory_kb/1024 from sys.dm_os_sys_memory) as [total_memory_ram_os_mb],
   (select (total_physical_memory_kb - available_physical_memory_kb)/1024 from sys.dm_os_sys_memory) as memory_used_os,
   (select (total_physical_memory_kb - available_physical_memory_kb)/1024 from sys.dm_os_sys_memory) *100 / (select total_physical_memory_kb/1024 from sys.dm_os_sys_memory) as percentage_memory_used_os,
   100 - ((select (total_physical_memory_kb - available_physical_memory_kb)/1024 from sys.dm_os_sys_memory) *100 / (select total_physical_memory_kb/1024 from sys.dm_os_sys_memory)) as [percentage_available_memory_ram_os],
   (select available_physical_memory_kb/1024 from sys.dm_os_sys_memory) as [available_memory_ram_os_mb],
    committed_kb/1024 as [committed_memory_mb],
max_workers_count as [max_workers_count],
affinity_type_desc as [affinity_type],
 virtual_machine_type_desc as [virtual_machine_type],
 softnuma_configuration_desc as [soft_numa_configuration],

   (select cntr_value / 1024 from sys.dm_os_performance_counters pc where   [object_name] like '%:Memory Manager%' and counter_name = 'Total Server Memory (KB)'  )     [total_sql_server_memory_mb],

   (select value_in_use from sys.configurations where name like '%max server memory%') as [max_sql_server_memory_ram_mb],
   (select system_memory_state_desc from sys.dm_os_sys_memory) as [system_memory_state],
   (select [cntr_value] from sys.dm_os_performance_counters where [object_name] like '%manager%' and [counter_name] = 'page life expectancy') as [page_life_expectancy]

from sys.dm_os_sys_info ;
$q_mssql_hw$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Inventario diario de hardware, CPU, RAM y PLE (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'info_hardware'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: info_hardware (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'info_hardware';