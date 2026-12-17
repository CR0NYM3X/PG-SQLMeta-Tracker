/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.innodb_locks (MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/18_mysql_innodb_locks.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_innodb_locks en prttb) +
                         Fotografía vigente (mysql.innodb_locks LOGGED)
   PRERREQUISITO MYSQL : GRANT PROCESS ON *.* TO '<usuario>'@'<host>';
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'innodb_locks',
    TRUE,
    TRUE,
    'MySQL: Fotografía de transacciones activas y bloqueos en InnoDB (estado, inicio, tiempo en espera, filas/tablas bloqueadas y SQL) desde information_schema.innodb_trx (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 11 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'innodb_locks'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'trx_id',                  'VARCHAR(32)'),
    (2,  'trx_state',               'VARCHAR(16)'),
    (3,  'trx_started',             'TIMESTAMP'),
    (4,  'trx_wait_started',        'TIMESTAMP'),
    (5,  'trx_mysql_thread_id',     'BIGINT'),
    (6,  'trx_query',               'TEXT'),
    (7,  'trx_operation_state',     'VARCHAR(64)'),
    (8,  'trx_tables_locked',       'BIGINT'),
    (9,  'trx_rows_locked',         'BIGINT'),
    (10, 'trx_rows_modified',       'BIGINT'),
    (11, 'trx_isolation_level',     'VARCHAR(32)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'innodb_locks';

-- 3. Aprovisionar Físicamente mysql.his_innodb_locks (prttb.mysql_his_innodb_locks_*) + mysql.innodb_locks (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'innodb_locks',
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'innodb_locks'),
    'mysql_innodb_locks',
$q_ilocks$
SELECT
    trx_id,
    trx_state,
    trx_started,
    trx_wait_started,
    trx_mysql_thread_id,
    trx_query,
    trx_operation_state,
    trx_tables_locked,
    trx_rows_locked,
    trx_rows_modified,
    trx_isolation_level
FROM information_schema.innodb_trx
ORDER BY trx_started ASC
$q_ilocks$,
    'SERVER',
    0,
    0,
    NULL,
    '5.5',
    '9.99',
    'MySQL 5.5-9.x: Transacciones activas y bloqueos de InnoDB desde information_schema.innodb_trx'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_innodb_locks'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Fotografía de transacciones activas y bloqueos InnoDB MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_innodb_locks';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_innodb_locks'
ORDER BY q.min_version;
