/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.routines_info (MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/03_mysql_routines_info.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_routines_info en prttb) +
                         Fotografía vigente (mysql.routines_info LOGGED)
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'routines_info',
    TRUE,
    TRUE,
    'MySQL: Inventario diario de funciones y procedimientos almacenados, seguridad (DEFINER/INVOKER) y código fuente desde information_schema.routines (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 12 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'routines_info'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'routine_schema',     'VARCHAR(64)'),
    (2,  'routine_name',       'VARCHAR(64)'),
    (3,  'routine_type',       'VARCHAR(20)'),
    (4,  'data_type',          'VARCHAR(64)'),
    (5,  'is_deterministic',   'VARCHAR(3)'),
    (6,  'sql_data_access',    'VARCHAR(64)'),
    (7,  'security_type',      'VARCHAR(10)'),
    (8,  'definer',            'VARCHAR(288)'),
    (9,  'created',            'TIMESTAMP'),
    (10, 'last_altered',       'TIMESTAMP'),
    (11, 'routine_comment',    'TEXT'),
    (12, 'routine_definition', 'TEXT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'routines_info';

-- 3. Aprovisionar Físicamente mysql.his_routines_info (prttb.mysql_his_routines_info_*) + mysql.routines_info (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'routines_info',
    p_verbose       => TRUE
);

-- 4. Registrar la Consulta en fdw.cat_queries (Compatible con pushdown nativo mysql_fdw 1.2)
INSERT INTO fdw.cat_queries (
    id_dbms,
    id_target_table,
    query_name,
    query,
    lvl_exec,
    fetch_batch_size,
    fetch_delay_ms,
    process_timeout_sec,
    min_version,
    max_version,
    description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE dbms_code = 'MYSQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'routines_info'),
    'mysql_routines_info',
$q_rtn_info$
SELECT
    routine_schema,
    routine_name,
    routine_type,
    data_type,
    is_deterministic,
    sql_data_access,
    security_type,
    definer,
    created,
    last_altered,
    routine_comment,
    routine_definition
FROM information_schema.routines
WHERE routine_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
ORDER BY routine_schema, routine_type, routine_name
$q_rtn_info$,
    'SERVER',
    0,
    0,
    NULL,
    '5.5',
    '9.99',
    'MySQL 5.5-9.x: Inventario diario de funciones y procedimientos almacenados desde information_schema.routines'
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

-- 5. Registrar Agenda Diaria (DAILY)
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_routines_info'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario diario de funciones y procedimientos MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_routines_info';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_routines_info'
ORDER BY q.min_version;
