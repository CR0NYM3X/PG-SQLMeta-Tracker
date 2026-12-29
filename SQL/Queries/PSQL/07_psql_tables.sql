-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.tables (3 RANGOS DE VERSIÓN: PG 8.0 -> 18.99)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_tables + Vigente psql.tables)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'tables',
    TRUE,
    TRUE,
    'PG: Inventario de tablas, tablas particionadas, tamaño y metadatos por base de datos (DATABASE-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 11 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'tables'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'db',            'VARCHAR(255)'),
    (2,  'schema',        'VARCHAR(255)'),
    (3,  'table_name',    'VARCHAR(255)'),
    (4,  'type',          'VARCHAR(255)'),
    (5,  'owner',         'VARCHAR(255)'),
    (6,  'persistence',   'VARCHAR(255)'),
    (7,  'access_method', 'VARCHAR(255)'),
    (8,  'size',          'NUMERIC(14,2)'),
    (9,  'unit_size',     'VARCHAR(100)'),
    (10, 'description',   'TEXT'),
    (11, 'create_date',   'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'tables';

-- 3. Aprovisionar Físicamente psql.his_tables (particionada prttb.psql_his_tables_*) + psql.tables (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'tables',
    p_verbose       => TRUE
);

-- 4. Registrar las 3 Versiones de la Consulta tables usando Dollar-Quoting ($$)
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
    -- Rango 1: PostgreSQL 8.00 - 8.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'tables'),
        'tables',
$q_tbl_v8$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    c.relname::VARCHAR(255) AS table_name,
    CASE c.relkind
        WHEN 'r' THEN 'table'
        WHEN 'v' THEN 'view'
        WHEN 'm' THEN 'materialized view'
        WHEN 'i' THEN 'index'
        WHEN 'S' THEN 'sequence'
        WHEN 't' THEN 'TOAST table'
        WHEN 'f' THEN 'foreign table'
        WHEN 'p' THEN 'partitioned table'
        WHEN 'I' THEN 'partitioned index'
    END::VARCHAR(255) AS type,
    pg_catalog.pg_get_userbyid(c.relowner)::VARCHAR(255) AS owner,
    NULL::VARCHAR(255) AS persistence,
    am.amname::VARCHAR(255) AS access_method,
    (split_part(pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)), ' ', 1))::NUMERIC(14,2) AS size,
    (split_part(pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)), ' ', 2))::VARCHAR(100) AS unit_size,
    pg_catalog.obj_description(c.oid, 'pg_class')::TEXT AS description,
    NULL::TIMESTAMPTZ AS create_date
FROM pg_catalog.pg_class c
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.pronamespace
LEFT JOIN pg_catalog.pg_am am       ON am.oid = c.relam
WHERE c.relkind IN ('r', 'p', '')
  AND n.nspname <> 'pg_catalog'
  AND n.nspname !~ '^pg_toast'
  AND n.nspname <> 'information_schema'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) IS NOT NULL
ORDER BY 1, 2, 3
$q_tbl_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        8.99,
        'PG 8.x: Inventario de tablas y tamaños por base de datos (fun_monthly_task)'
    ),

    -- Rango 2: PostgreSQL 9.00 - 10.99 (cubre también 9.0.x sin hueco)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'tables'),
        'tables',
$q_tbl_v9$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    c.relname::VARCHAR(255) AS table_name,
    CASE c.relkind
        WHEN 'r' THEN 'table'
        WHEN 'v' THEN 'view'
        WHEN 'm' THEN 'materialized view'
        WHEN 'i' THEN 'index'
        WHEN 'S' THEN 'sequence'
        WHEN 't' THEN 'TOAST table'
        WHEN 'f' THEN 'foreign table'
        WHEN 'p' THEN 'partitioned table'
        WHEN 'I' THEN 'partitioned index'
    END::VARCHAR(255) AS type,
    pg_catalog.pg_get_userbyid(c.relowner)::VARCHAR(255) AS owner,
    CASE c.relpersistence
        WHEN 'p' THEN 'permanent'
        WHEN 't' THEN 'temporary'
        WHEN 'u' THEN 'unlogged'
    END::VARCHAR(255) AS persistence,
    am.amname::VARCHAR(255) AS access_method,
    (split_part(pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)), ' ', 1))::NUMERIC(14,2) AS size,
    (split_part(pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)), ' ', 2))::VARCHAR(100) AS unit_size,
    pg_catalog.obj_description(c.oid, 'pg_class')::TEXT AS description,
    NULL::TIMESTAMPTZ AS create_date
FROM pg_catalog.pg_class c
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_catalog.pg_am am       ON am.oid = c.relam
WHERE c.relkind IN ('r', 'p', '')
  AND n.nspname <> 'pg_catalog'
  AND n.nspname !~ '^pg_toast'
  AND n.nspname <> 'information_schema'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) IS NOT NULL
ORDER BY 1, 2, 3
$q_tbl_v9$,
        'DATABASE',
        0,
        0,
        NULL,
        9.00,
        10.99,
        'PG 9.0-10.x: Inventario de tablas con persistencia y método de acceso (fun_monthly_task)'
    ),

    -- Rango 3: PostgreSQL 11.00 - 18.99 (con protección de permisos Cloud/No-Superuser en pg_stat_file)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'tables'),
        'tables',
$q_tbl_v11$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    c.relname::VARCHAR(255) AS table_name,
    CASE c.relkind
        WHEN 'r' THEN 'table'
        WHEN 'v' THEN 'view'
        WHEN 'm' THEN 'materialized view'
        WHEN 'i' THEN 'index'
        WHEN 'S' THEN 'sequence'
        WHEN 't' THEN 'TOAST table'
        WHEN 'f' THEN 'foreign table'
        WHEN 'p' THEN 'partitioned table'
        WHEN 'I' THEN 'partitioned index'
    END::VARCHAR(255) AS type,
    pg_catalog.pg_get_userbyid(c.relowner)::VARCHAR(255) AS owner,
    CASE c.relpersistence
        WHEN 'p' THEN 'permanent'
        WHEN 't' THEN 'temporary'
        WHEN 'u' THEN 'unlogged'
    END::VARCHAR(255) AS persistence,
    am.amname::VARCHAR(255) AS access_method,
    (split_part(pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)), ' ', 1))::NUMERIC(14,2) AS size,
    (split_part(pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)), ' ', 2))::VARCHAR(100) AS unit_size,
    pg_catalog.obj_description(c.oid, 'pg_class')::TEXT AS description,
    CASE
        WHEN c.relkind = 'r'
         AND pg_catalog.pg_relation_filepath(c.oid) IS NOT NULL
         AND pg_catalog.pg_has_role(current_user, 'pg_read_server_files', 'MEMBER')
        THEN (pg_catalog.pg_stat_file(pg_catalog.pg_relation_filepath(c.oid), true)).modification
        ELSE NULL
    END::TIMESTAMPTZ AS create_date
FROM pg_catalog.pg_class c
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_catalog.pg_am am       ON am.oid = c.relam
WHERE c.relkind IN ('r', 'p', '')
  AND n.nspname <> 'pg_catalog'
  AND n.nspname !~ '^pg_toast'
  AND n.nspname <> 'information_schema'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) IS NOT NULL
ORDER BY 1, 2, 3
$q_tbl_v11$,
        'DATABASE',
        0,
        0,
        NULL,
        11.00,
        18.99,
        'PG 11-18.x: Inventario completo de tablas con timestamp físico seguro (fun_monthly_task)'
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

-- 5. Registrar Agenda Mensual (fun_monthly_task -> MONTHLY) para las 3 variantes de versión
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'tables'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_monthly_task: Inventario mensual de tablas PG (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'MONTHLY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'tables';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'tables'
ORDER BY q.min_version;