/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.foreign_keys (MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/07_mysql_foreign_keys.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_foreign_keys en prttb) +
                         Fotografía vigente (mysql.foreign_keys LOGGED)
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'foreign_keys',
    TRUE,
    TRUE,
    'MySQL: Inventario diario de llaves foráneas e integridad referencial entre tablas y esquemas desde information_schema.key_column_usage (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 9 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'foreign_keys'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'table_schema',            'VARCHAR(64)'),
    (2, 'table_name',              'VARCHAR(64)'),
    (3, 'constraint_name',         'VARCHAR(64)'),
    (4, 'ordinal_position',        'INT'),
    (5, 'column_name',             'VARCHAR(64)'),
    (6, 'referenced_table_schema', 'VARCHAR(64)'),
    (7, 'referenced_table_name',   'VARCHAR(64)'),
    (8, 'referenced_column_name',  'VARCHAR(64)'),
    (9, 'position_in_unique_constraint', 'INT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'foreign_keys';

-- 3. Aprovisionar Físicamente mysql.his_foreign_keys (prttb.mysql_his_foreign_keys_*) + mysql.foreign_keys (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'foreign_keys',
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'foreign_keys'),
    'mysql_foreign_keys',
$q_fk_info$
SELECT
    table_schema,
    table_name,
    constraint_name,
    ordinal_position,
    column_name,
    referenced_table_schema,
    referenced_table_name,
    referenced_column_name,
    position_in_unique_constraint
FROM information_schema.key_column_usage
WHERE table_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
  AND referenced_table_name IS NOT NULL
ORDER BY table_schema, table_name, constraint_name, ordinal_position
$q_fk_info$,
    'SERVER',
    0,
    0,
    NULL,
    '5.5',
    '9.99',
    'MySQL 5.5-9.x: Inventario diario de llaves foráneas y columnas referenciadas desde information_schema.key_column_usage'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_foreign_keys'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario diario de llaves foráneas MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_foreign_keys';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_foreign_keys'
ORDER BY q.min_version;
