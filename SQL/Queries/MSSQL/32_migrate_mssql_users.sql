-- =========================================================================================
-- ARCHIVO 2/3: mssql.users (SQL Server 10.00 -> 17.99 | DAILY | DATABASE-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'users',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de usuarios de base de datos, usuarios huérfanos y tipo de autenticación (DATABASE-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'users'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'db_name',                  'VARCHAR(255)'),
    (2,  'name',                     'VARCHAR(255)'),
    (3,  'grantee_is_disabled',      'INTEGER'),
    (4,  'orphaned_users',           'INTEGER'),
    (5,  'type_desc',                'VARCHAR(255)'),
    (6,  'sid',                      'BYTEA'),
    (7,  'create_date',              'TIMESTAMP'),
    (8,  'modify_date',              'TIMESTAMP'),
    (9,  'authentication_type',      'INTEGER'),
    (10, 'authentication_type_desc', 'VARCHAR(255)'),
    (11, 'default_schema_name',      'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'users';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'users',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'users'),
    'users_mssql',
$q_mssql_users$
        select
        db_name() AS db_name
        , a.name
        ,CASE WHEN b.type_desc = 'DATABASE_ROLE'  THEN 0  ELSE ISNULL( is_disabled ,0) END  as  grantee_is_disabled
        ,CASE WHEN b.type_desc = 'DATABASE_ROLE'  THEN 0  ELSE CASE WHEN is_disabled is null   THEN 1 ELSE 0 END  END  as  orphaned_users
        , a.type_desc
        , a.sid
        , a.create_date
        , a.modify_date
        , authentication_type
        , authentication_type_desc
        , default_schema_name

        from sys.database_principals as a
        left join sys.server_principals as b  on a.sid   =b.sid
        --left join sys.server_principals as b  on a.name COLLATE SQL_Latin1_General_CP1_CI_AS =b.name COLLATE SQL_Latin1_General_CP1_CI_AS
        where NOT a.type_desc   IN('DATABASE_ROLE') AND not a.NAME like '##%' and not a.NAME in('sa','dbo','guest','INFORMATION_SCHEMA','sys');
$q_mssql_users$,
    'DATABASE',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Inventario diario de database principals y detección de usuarios huérfanos (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'users_mssql'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: users_mssql (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'users_mssql';