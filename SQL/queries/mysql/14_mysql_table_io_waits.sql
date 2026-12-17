/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.table_io_waits (MySQL 5.6 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/14_mysql_table_io_waits.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_table_io_waits en prttb) +
                         Fotografía vigente (mysql.table_io_waits LOGGED)
   PRERREQUISITO MYSQL : GRANT SELECT ON performance_schema.table_io_waits_summary_by_table TO '<usuario>'@'<host>';
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'table_io_waits',
    TRUE,
    TRUE,
    'MySQL 5.6+: Estadísticas acumuladas de actividad I/O (read, insert, update, delete y tiempos de espera) por tabla desde performance_schema.table_io_waits_summary_by_table (SERVER-level)'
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
    WHERE target_schema = 'mysql' AND target_table = 'table_io_waits'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'object_schema',    'VARCHAR(64)'),
    (2,  'object_name',      'VARCHAR(64)'),
    (3,  'count_star',       'BIGINT'),
    (4,  'sum_timer_wait',   'BIGINT'),
    (5,  'count_fetch',      'BIGINT'),
    (6,  'sum_timer_fetch',  'BIGINT'),
    (7,  'count_insert',     'BIGINT'),
    (8,  'sum_timer_insert', 'BIGINT'),
    (9,  'count_update',     'BIGINT'),
    (10, 'sum_timer_update', 'BIGINT'),
    (11, 'count_delete',     'BIGINT'),
    (12, 'sum_timer_delete', 'BIGINT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'table_io_waits';

-- 3. Aprovisionar Físicamente mysql.his_table_io_waits (prttb.mysql_his_table_io_waits_*) + mysql.table_io_waits (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'table_io_waits',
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'table_io_waits'),
    'mysql_table_io_waits',
$q_tiow$
SELECT
    object_schema,
    object_name,
    count_star,
    sum_timer_wait,
    count_fetch,
    sum_timer_fetch,
    count_insert,
    sum_timer_insert,
    count_update,
    sum_timer_update,
    count_delete,
    sum_timer_delete
FROM performance_schema.table_io_waits_summary_by_table
WHERE object_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
ORDER BY sum_timer_wait DESC
$q_tiow$,
    'SERVER',
    0,
    0,
    NULL,
    '5.6',
    '9.99',
    'MySQL 5.6-9.x: Estadísticas acumuladas de actividad I/O y waits por tabla desde performance_schema.table_io_waits_summary_by_table'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_table_io_waits'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario de actividad I/O y waits por tabla MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_table_io_waits';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_table_io_waits'
ORDER BY q.min_version;
