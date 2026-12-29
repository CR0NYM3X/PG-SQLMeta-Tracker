/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.indexes_info (2 RANGOS DE VERSIÓN: MySQL 5.5 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/04_mysql_indexes_info.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_indexes_info en prttb) +
                         Fotografía vigente (mysql.indexes_info LOGGED)
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'indexes_info',
    TRUE,
    TRUE,
    'MySQL: Inventario diario de índices, columnas, unicidad, tipo (BTREE/FULLTEXT), cardinalidad y visibilidad desde information_schema.statistics (SERVER-level)'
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
    WHERE target_schema = 'mysql' AND target_table = 'indexes_info'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'table_schema',  'VARCHAR(64)'),
    (2,  'table_name',    'VARCHAR(64)'),
    (3,  'index_name',    'VARCHAR(64)'),
    (4,  'seq_in_index',  'INT'),
    (5,  'column_name',   'VARCHAR(64)'),
    (6,  'non_unique',    'SMALLINT'),
    (7,  'index_type',    'VARCHAR(16)'),
    (8,  'collation',     'VARCHAR(2)'),
    (9,  'cardinality',   'BIGINT'),
    (10, 'sub_part',      'BIGINT'),
    (11, 'nullable',      'VARCHAR(3)'),
    (12, 'is_visible',    'VARCHAR(3)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'indexes_info';

-- 3. Aprovisionar Físicamente mysql.his_indexes_info (prttb.mysql_his_indexes_info_*) + mysql.indexes_info (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'indexes_info',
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
    -- Rango 1: MySQL 5.5 - 5.7.99 (sin columna is_visible en information_schema.statistics)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE dbms_code = 'MYSQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'indexes_info'),
        'mysql_indexes_info',
$q_idx_v57$
SELECT
    table_schema,
    table_name,
    index_name,
    seq_in_index,
    column_name,
    non_unique,
    index_type,
    collation,
    cardinality,
    sub_part,
    nullable,
    'YES' AS is_visible
FROM information_schema.statistics
WHERE table_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
ORDER BY table_schema, table_name, index_name, seq_in_index
$q_idx_v57$,
        'SERVER',
        0,
        0,
        NULL,
        '5.5',
        '5.7.99',
        'MySQL 5.5-5.7: Inventario diario de índices y cardinalidad desde information_schema.statistics (sin is_visible)'
    ),

    -- Rango 2: MySQL 8.0 - 9.99 / 8.0.46 (incluye columna nativa is_visible)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE dbms_code = 'MYSQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'indexes_info'),
        'mysql_indexes_info',
$q_idx_v8$
SELECT
    table_schema,
    table_name,
    index_name,
    seq_in_index,
    column_name,
    non_unique,
    index_type,
    collation,
    cardinality,
    sub_part,
    nullable,
    is_visible
FROM information_schema.statistics
WHERE table_schema NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
ORDER BY table_schema, table_name, index_name, seq_in_index
$q_idx_v8$,
        'SERVER',
        0,
        0,
        NULL,
        '8.0',
        '9.99',
        'MySQL 8.0-9.x: Inventario diario de índices, cardinalidad y visibilidad desde information_schema.statistics'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_indexes_info'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Inventario diario de índices MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_indexes_info';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_indexes_info'
ORDER BY q.min_version;
