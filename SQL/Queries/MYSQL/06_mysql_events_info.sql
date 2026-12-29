/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.events_info (MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/06_mysql_events_info.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_events_info en prttb) +
                         Fotografía vigente (mysql.events_info LOGGED)
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'events_info',
    TRUE,
    TRUE,
    'MySQL: Inventario diario de eventos programados (Event Scheduler), frecuencia, estado, definer, última ejecución y código SQL desde information_schema.events (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 16 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'events_info'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'event_schema',     'VARCHAR(64)'),
    (2,  'event_name',       'VARCHAR(64)'),
    (3,  'definer',          'VARCHAR(288)'),
    (4,  'time_zone',        'VARCHAR(64)'),
    (5,  'event_type',       'VARCHAR(10)'),
    (6,  'execute_at',       'TIMESTAMP'),
    (7,  'interval_value',   'VARCHAR(256)'),
    (8,  'interval_field',   'VARCHAR(20)'),
    (9,  'starts',           'TIMESTAMP'),
    (10, 'ends',             'TIMESTAMP'),
    (11, 'status',           'VARCHAR(20)'),
    (12, 'on_completion',    'VARCHAR(15)'),
    (13, 'created',          'TIMESTAMP'),
    (14, 'last_altered',     'TIMESTAMP'),
    (15, 'last_executed',    'TIMESTAMP'),
    (16, 'event_definition', 'TEXT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'events_info';

-- 3. Aprovisionar Físicamente mysql.his_events_info (prttb.mysql_his_events_info_*) + mysql.events_info (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'events_info',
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'events_info'),
    'mysql_events_info',
$q_evt_info$
SELECT
    event_schema,
    event_name,
    definer,
    time_zone,
    event_type,
    execute_at,
    interval_value,
    interval_field,
    starts,
    ends,
    status,
    on_completion,
    created,
    last_altered,
    last_executed,
    event_definition
FROM information_schema.events
WHERE event_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
ORDER BY event_schema, event_name
$q_evt_info$,
    'SERVER',
    0,
    0,
    NULL,
    '5.5',
    '9.99',
    'MySQL 5.5-9.x: Inventario diario de eventos programados (Event Scheduler) desde information_schema.events'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_events_info'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario diario de eventos programados MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_events_info';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_events_info'
ORDER BY q.min_version;
