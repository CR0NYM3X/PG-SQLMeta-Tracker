-- =========================================================================================
-- ARCHIVO 3/3: mssql.xp_fixeddrives (SQL Server 10.00-13.99 + 14.00-17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'xp_fixeddrives',
    TRUE,
    TRUE,
    'MSSQL: Monitoreo diario de espacio libre en MB por unidad de disco fija (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'xp_fixeddrives'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'drive',         'VARCHAR'),
    (2, 'mb_free_space', 'BIGINT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'xp_fixeddrives';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'xp_fixeddrives',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES
    -- Registro 4: xp_fixeddrives_plus (SQL Server 2008 - 2016 | 10.00 - 13.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'xp_fixeddrives'),
        'xp_fixeddrives_plus',
$q_mssql_drives_v10$
exec xp_fixeddrives_plus;
$q_mssql_drives_v10$,
        'SERVER',
        0,
        0,
        NULL,
        10.00,
        13.99,
        'MSSQL 2008-2016: Espacio libre en MB por unidad via xp_fixeddrives_plus (fun_daily_task)'
    ),

    -- Registro 3: xp_fixeddrives (SQL Server 2017 - 2025 | 14.00 - 17.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'xp_fixeddrives'),
        'xp_fixeddrives',
$q_mssql_drives_v14$
        SELECT
                fixed_drive_path as drive
                ,(free_space_in_bytes / 1024 / 1024)   as mb_free_space
        FROM sys.dm_os_enumerate_fixed_drives;
$q_mssql_drives_v14$,
        'SERVER',
        0,
        0,
        NULL,
        14.00,
        17.99,
        'MSSQL 2017-2025: Espacio libre en MB por unidad via sys.dm_os_enumerate_fixed_drives (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER')
      AND q.id_target_table = (
          SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'xp_fixeddrives'
      )
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: ' || q.query_name || ' (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER')
  AND q.id_target_table = (
      SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'xp_fixeddrives'
  );