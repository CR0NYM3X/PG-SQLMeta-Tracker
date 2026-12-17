/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.triggers_info (MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/05_mysql_triggers_info.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_triggers_info en prttb) +
                         Fotografía vigente (mysql.triggers_info LOGGED)
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'triggers_info',
    TRUE,
    TRUE,
    'MySQL: Inventario diario de disparadores (triggers), evento, tabla afectada, definer y código fuente desde information_schema.triggers (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 10 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'triggers_info'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'trigger_schema',      'VARCHAR(64)'),
    (2,  'trigger_name',        'VARCHAR(64)'),
    (3,  'event_object_schema', 'VARCHAR(64)'),
    (4,  'event_object_table',  'VARCHAR(64)'),
    (5,  'event_manipulation',  'VARCHAR(10)'),
    (6,  'action_timing',       'VARCHAR(10)'),
    (7,  'action_order',        'INT'),
    (8,  'definer',             'VARCHAR(288)'),
    (9,  'created',             'TIMESTAMP'),
    (10, 'action_statement',    'TEXT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'triggers_info';

-- 3. Aprovisionar Físicamente mysql.his_triggers_info (prttb.mysql_his_triggers_info_*) + mysql.triggers_info (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'triggers_info',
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'triggers_info'),
    'mysql_triggers_info',
$q_trg_info$
SELECT
    trigger_schema,
    trigger_name,
    event_object_schema,
    event_object_table,
    event_manipulation,
    action_timing,
    action_order,
    definer,
    created,
    action_statement
FROM information_schema.triggers
WHERE trigger_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
ORDER BY trigger_schema, event_object_table, action_timing, event_manipulation, action_order
$q_trg_info$,
    'SERVER',
    0,
    0,
    NULL,
    '5.5',
    '9.99',
    'MySQL 5.5-9.x: Inventario diario de triggers, tabla afectada, definer y definición SQL desde information_schema.triggers'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_triggers_info'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario diario de triggers MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_triggers_info';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_triggers_info'
ORDER BY q.min_version;
