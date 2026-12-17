/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.partitions_info (MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/16_mysql_partitions_info.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_partitions_info en prttb) +
                         Fotografía vigente (mysql.partitions_info LOGGED)
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'partitions_info',
    TRUE,
    TRUE,
    'MySQL: Inventario diario de particiones de tablas (método, expresión, filas estimadas y peso en bytes) desde information_schema.partitions (SERVER-level)'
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
    WHERE target_schema = 'mysql' AND target_table = 'partitions_info'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'table_schema',              'VARCHAR(64)'),
    (2,  'table_name',                'VARCHAR(64)'),
    (3,  'partition_name',            'VARCHAR(64)'),
    (4,  'partition_ordinal_position','INT'),
    (5,  'partition_method',          'VARCHAR(18)'),
    (6,  'partition_expression',      'TEXT'),
    (7,  'partition_description',     'TEXT'),
    (8,  'table_rows',                'BIGINT'),
    (9,  'data_length',               'BIGINT'),
    (10, 'index_length',              'BIGINT'),
    (11, 'data_free',                 'BIGINT'),
    (12, 'create_time',               'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'partitions_info';

-- 3. Aprovisionar Físicamente mysql.his_partitions_info (prttb.mysql_his_partitions_info_*) + mysql.partitions_info (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'partitions_info',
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'partitions_info'),
    'mysql_partitions_info',
$q_part$
SELECT
    table_schema,
    table_name,
    partition_name,
    partition_ordinal_position,
    partition_method,
    partition_expression,
    partition_description,
    table_rows,
    data_length,
    index_length,
    data_free,
    create_time
FROM information_schema.partitions
WHERE table_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
  AND partition_name IS NOT NULL
ORDER BY table_schema, table_name, partition_ordinal_position
$q_part$,
    'SERVER',
    0,
    0,
    NULL,
    '5.5',
    '9.99',
    'MySQL 5.5-9.x: Inventario diario de particiones de tablas desde information_schema.partitions'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_partitions_info'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario diario de particiones MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_partitions_info';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_partitions_info'
ORDER BY q.min_version;
