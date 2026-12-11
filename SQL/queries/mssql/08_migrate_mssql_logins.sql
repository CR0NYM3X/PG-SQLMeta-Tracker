-- =========================================================================================
-- ARCHIVO 8/10: mssql.logins (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'logins',
    TRUE,
    TRUE,
    'MSSQL: Auditoría diaria de inicios de sesión SQL/Windows/Grupos, políticas y hashes de contraseña (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'logins'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'name',                  'VARCHAR(255)'),
    (2,  'type_desc',             'VARCHAR(255)'),
    (3,  'is_disabled',           'INTEGER'),
    (4,  'sid',                   'BYTEA'),
    (5,  'create_date',           'TIMESTAMP'),
    (6,  'modify_date',           'TIMESTAMP'),
    (7,  'default_db',            'VARCHAR(255)'),
    (8,  'is_policy_checked',     'INTEGER'),
    (9,  'is_expiration_checked', 'INTEGER'),
    (10, 'password_hash',         'BYTEA')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'logins';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'logins',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'logins'),
    'logins',
$q_mssql_logins$
select
a.name
, a.type_desc
,a.is_disabled
,a.sid
,a.create_date
,a.modify_date
, a.default_database_name as default_db
,is_policy_checked
,is_expiration_checked
,password_hash
from  sys.server_principals as a
left join sys.sql_logins  as b on a.name = b.name
where a.type IN ('S', 'U', 'G') and not a.name like '##%' and not a.name like 'NT %\%' ;
$q_mssql_logins$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Inventario diario de logins y políticas de contraseña (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'logins'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: logins (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'logins';