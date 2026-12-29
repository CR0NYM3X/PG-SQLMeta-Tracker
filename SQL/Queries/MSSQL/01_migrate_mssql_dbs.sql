-- =========================================================================================
-- ARCHIVO 1/10: mssql.dbs (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'dbs',
    TRUE,
    TRUE,
    'MSSQL: Inventario diario de bases de datos, tamaños MDF/LDF en GB, recovery model y flags de seguridad (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'dbs'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'db',                  'VARCHAR(255)'),
    (2,  'user_access_desc',    'VARCHAR(255)'),
    (3,  'state_desc',          'VARCHAR(255)'),
    (4,  'owner',               'VARCHAR(255)'),
    (5,  'total_size_gb',       'NUMERIC(20,2)'),
    (6,  'ldf_size_gb',         'NUMERIC(20,2)'),
    (7,  'mdf_size_gb',         'NUMERIC(20,2)'),
    (8,  'collation_name',      'VARCHAR(255)'),
    (9,  'recovery_model_desc', 'VARCHAR(255)'),
    (10, 'compatibility_level', 'INTEGER'),
    (11, 'is_trustworthy_on',   'INTEGER'),
    (12, 'is_encrypted',        'INTEGER'),
    (13, 'is_read_only',        'INTEGER'),
    (14, 'is_db_chaining_on',   'INTEGER'),
    (15, 'create_date',         'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'dbs';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'dbs',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'dbs'),
    'dbs',
$q_mssql_dbs$
SELECT
db = DB_NAME(mast.database_id)
,db.user_access_desc
,db.state_desc
,suser_sname(owner_sid) as owner
, total_size_gb = CAST((SUM(size) * 8. / 1024)/1024 AS DECIMAL(20,2))
, ldf_size_gb = CAST((SUM(CASE WHEN type_desc = 'LOG' THEN size END) * 8. / 1024 )/1024 AS DECIMAL(20,2))
, mdf_size_gb = CAST((SUM(CASE WHEN type_desc = 'ROWS' THEN size END) * 8. / 1024)/1024 AS DECIMAL(20,2))
,db.collation_name
,db.recovery_model_desc
,db.compatibility_level
,db.is_trustworthy_on
,db.is_encrypted
,db.is_read_only
,db.is_db_chaining_on
,db.create_date
FROM sys.master_files as mast WITH(NOWAIT)
left join  sys.databases as db on db.database_id = mast.database_id

--where mast.database_id > 4 --- skip system databases
GROUP BY
mast.database_id
,suser_sname(owner_sid)
,db.collation_name
,db.user_access_desc
,db.state_desc
,db.recovery_model_desc
,db.compatibility_level
,db.is_trustworthy_on
,db.is_encrypted
,db.is_read_only
,db.is_db_chaining_on
,db.create_date;
$q_mssql_dbs$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Inventario diario de bases de datos y tamaños GB (fun_daily_task)'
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
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'dbs'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: dbs (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'dbs';