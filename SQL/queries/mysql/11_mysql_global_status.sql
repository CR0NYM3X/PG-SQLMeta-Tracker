/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.global_status (2 RANGOS DE VERSIÓN: MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/11_mysql_global_status.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_global_status en prttb) +
                         Fotografía vigente (mysql.global_status LOGGED)
   PRERREQUISITO MYSQL : GRANT SELECT ON performance_schema.global_status TO '<usuario>'@'<host>';
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'global_status',
    TRUE,
    TRUE,
    'MySQL: Fotografía de contadores y métricas globales de estado del motor (conexiones, slow queries, hilos, InnoDB buffer pool) (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 2 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'global_status'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'variable_name',  'VARCHAR(255)'),
    (2, 'variable_value', 'TEXT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'global_status';

-- 3. Aprovisionar Físicamente mysql.his_global_status (prttb.mysql_his_global_status_*) + mysql.global_status (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'global_status',
    p_verbose       => TRUE
);

-- 4. Registrar las 2 Versiones de la Consulta en fdw.cat_queries (Compatible con pushdown nativo mysql_fdw 1.2)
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
VALUES
    -- Rango 1: MySQL 5.5 - 5.6 (information_schema.global_status)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE dbms_code = 'MYSQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'global_status'),
        'mysql_global_status',
$q_gst_v56$
SELECT
    variable_name,
    variable_value
FROM information_schema.global_status
ORDER BY variable_name
$q_gst_v56$,
        'SERVER',
        0,
        0,
        NULL,
        '5.5',
        '5.6.99',
        'MySQL 5.5-5.6: Métricas globales de estado desde information_schema.global_status'
    ),

    -- Rango 2: MySQL 5.7 - 9.99 / 8.0.46 (performance_schema.global_status)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE dbms_code = 'MYSQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'global_status'),
        'mysql_global_status',
$q_gst_v8$
SELECT
    variable_name,
    variable_value
FROM performance_schema.global_status
ORDER BY variable_name
$q_gst_v8$,
        'SERVER',
        0,
        0,
        NULL,
        '5.7',
        '9.99',
        'MySQL 5.7-9.x: Métricas globales de estado desde performance_schema.global_status'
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

-- 5. Registrar Agenda Diaria (DAILY) para las 2 variantes de versión
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_global_status'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario de métricas globales de estado MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_global_status';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_global_status'
ORDER BY q.min_version;
