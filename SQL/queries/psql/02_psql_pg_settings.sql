-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.pg_settings (2 RANGOS DE VERSIÓN: PG 8.0 -> 18.99)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_pg_settings + Vigente psql.pg_settings)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'pg_settings',
    TRUE,
    TRUE,
    'PG: Inventario diario de parámetros de configuración activa y archivo de origen en pg_settings (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 5 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_settings'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'name',       'VARCHAR(255)'),
    (2, 'setting',    'TEXT'),
    (3, 'category',   'VARCHAR(255)'),
    (4, 'sourcefile', 'TEXT'),
    (5, 'sourceline', 'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'pg_settings';

-- 3. Aprovisionar Físicamente psql.his_pg_settings (particionada prttb.psql_his_pg_settings_*) + psql.pg_settings (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'pg_settings',
    p_verbose       => TRUE
);

-- 4. Registrar las 2 Versiones de la Consulta pg_settings usando Dollar-Quoting ($$)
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
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_settings'),
        'pg_settings',
$q_set_v8$
SELECT
    name::VARCHAR(255) AS name,
    setting::TEXT AS setting,
    category::VARCHAR(255) AS category,
    NULL::TEXT AS sourcefile,
    NULL::VARCHAR(255) AS sourceline
FROM pg_catalog.pg_settings
ORDER BY name
$q_set_v8$,
        'SERVER',
        0,
        0,
        NULL,
        8.00,
        8.99,
        'PG 8.x: Inventario diario de parámetros en pg_settings (fun_daily_task)'
    ),

    -- Rango 2: PostgreSQL 9.00 - 18.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_settings'),
        'pg_settings',
$q_set_v9$
SELECT
    name::VARCHAR(255) AS name,
    setting::TEXT AS setting,
    category::VARCHAR(255) AS category,
    sourcefile::TEXT AS sourcefile,
    sourceline::VARCHAR(255) AS sourceline
FROM pg_catalog.pg_settings
ORDER BY name
$q_set_v9$,
        'SERVER',
        0,
        0,
        NULL,
        9.00,
        18.99,
        'PG 9.0-18.x: Inventario diario de parámetros en pg_settings con sourcefile y sourceline (fun_daily_task)'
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

-- 5. Registrar Agenda Diaria (fun_daily_task -> DAILY) para las 2 variantes de versión
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'pg_settings'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_daily_task: Inventario diario de parámetros pg_settings (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'pg_settings';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'pg_settings'
ORDER BY q.min_version;