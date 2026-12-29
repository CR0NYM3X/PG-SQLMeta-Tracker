-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.funproc (4 RANGOS DE VERSIÓN: PG 8.0 -> 18.99)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_funproc + Vigente psql.funproc)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'funproc',
    TRUE,
    TRUE,
    'PG: Inventario de funciones, procedimientos, fun triggers y agregados por base de datos (DATABASE-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 12 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'funproc'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'db',                  'VARCHAR(255)'),
    (2,  'schema',              'VARCHAR(255)'),
    (3,  'name',                'VARCHAR(255)'),
    (4,  'result_data_type',    'TEXT'),
    (5,  'argument_data_types', 'TEXT'),
    (6,  'type',                'VARCHAR(255)'),
    (7,  'volatility',          'VARCHAR(255)'),
    (8,  'parallel',            'VARCHAR(255)'),
    (9,  'owner',               'VARCHAR(255)'),
    (10, 'security',            'VARCHAR(255)'),
    (11, 'language',            'VARCHAR(255)'),
    (12, 'description',         'TEXT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'funproc';

-- 3. Aprovisionar Físicamente psql.his_funproc (particionada prttb.psql_his_funproc_*) + psql.funproc (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'funproc',
    p_verbose       => TRUE
);

-- 4. Registrar las 4 Versiones de la Consulta funproc usando Dollar-Quoting ($$)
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
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'funproc'),
        'funproc',
$q_v8$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    p.proname::VARCHAR(255) AS name,
    (CASE WHEN p.proretset THEN 'setof ' ELSE '' END ||
     pg_catalog.format_type(p.prorettype, NULL))::TEXT AS result_data_type,
    pg_catalog.oidvectortypes(p.proargtypes)::TEXT AS argument_data_types,
    NULL::VARCHAR(255) AS type,
    NULL::VARCHAR(255) AS volatility,
    NULL::VARCHAR(255) AS parallel,
    r.rolname::VARCHAR(255) AS owner,
    NULL::VARCHAR(255) AS security,
    l.lanname::VARCHAR(255) AS language,
    pg_catalog.obj_description(p.oid, 'pg_proc')::TEXT AS description
FROM pg_catalog.pg_proc p
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
LEFT JOIN pg_catalog.pg_language l  ON l.oid = p.prolang
JOIN pg_catalog.pg_roles r          ON r.oid = p.proowner
WHERE p.prorettype <> 'pg_catalog.cstring'::pg_catalog.regtype
  AND (p.proargtypes[0] IS NULL OR p.proargtypes[0] <> 'pg_catalog.cstring'::pg_catalog.regtype)
  AND NOT p.proisagg
  AND pg_catalog.pg_function_is_visible(p.oid)
ORDER BY 1, 2, 3, 4
$q_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        8.99,
        'PG 8.x: Inventario de funciones por base de datos (fun_monthly_task)'
    ),

    -- Rango 2: PostgreSQL 9.00 - 9.59
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'funproc'),
        'funproc',
$q_v90$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    p.proname::VARCHAR(255) AS name,
    pg_catalog.pg_get_function_result(p.oid)::TEXT AS result_data_type,
    pg_catalog.pg_get_function_arguments(p.oid)::TEXT AS argument_data_types,
    CASE
        WHEN p.proisagg THEN 'agg'
        WHEN p.proiswindow THEN 'window'
        WHEN p.prorettype = 'pg_catalog.trigger'::pg_catalog.regtype THEN 'trigger'
        ELSE 'func'
    END::VARCHAR(255) AS type,
    CASE
        WHEN p.provolatile = 'i' THEN 'immutable'
        WHEN p.provolatile = 's' THEN 'stable'
        WHEN p.provolatile = 'v' THEN 'volatile'
    END::VARCHAR(255) AS volatility,
    NULL::VARCHAR(255) AS parallel,
    pg_catalog.pg_get_userbyid(p.proowner)::VARCHAR(255) AS owner,
    NULL::VARCHAR(255) AS security,
    l.lanname::VARCHAR(255) AS language,
    pg_catalog.obj_description(p.oid, 'pg_proc')::TEXT AS description
FROM pg_catalog.pg_proc p
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
LEFT JOIN pg_catalog.pg_language l  ON l.oid = p.prolang
WHERE n.nspname <> 'pg_catalog'
  AND n.nspname <> 'information_schema'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) IS NOT NULL
ORDER BY 1, 2, 4
$q_v90$,
        'DATABASE',
        0,
        0,
        NULL,
        9.00,
        9.59,
        'PG 9.0-9.5: Inventario de funciones, triggers y agregados por BD (fun_monthly_task)'
    ),

    -- Rango 3: PostgreSQL 9.60 - 10.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'funproc'),
        'funproc',
$q_v96$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    p.proname::VARCHAR(255) AS name,
    pg_catalog.pg_get_function_result(p.oid)::TEXT AS result_data_type,
    pg_catalog.pg_get_function_arguments(p.oid)::TEXT AS argument_data_types,
    CASE
        WHEN p.proisagg THEN 'agg'
        WHEN p.proiswindow THEN 'window'
        WHEN p.prorettype = 'pg_catalog.trigger'::pg_catalog.regtype THEN 'trigger'
        ELSE 'normal'
    END::VARCHAR(255) AS type,
    CASE
        WHEN p.provolatile = 'i' THEN 'immutable'
        WHEN p.provolatile = 's' THEN 'stable'
        WHEN p.provolatile = 'v' THEN 'volatile'
    END::VARCHAR(255) AS volatility,
    CASE
        WHEN p.proparallel = 'r' THEN 'restricted'
        WHEN p.proparallel = 's' THEN 'safe'
        WHEN p.proparallel = 'u' THEN 'unsafe'
    END::VARCHAR(255) AS parallel,
    pg_catalog.pg_get_userbyid(p.proowner)::VARCHAR(255) AS owner,
    CASE WHEN prosecdef THEN 'definer' ELSE 'invoker' END::VARCHAR(255) AS security,
    l.lanname::VARCHAR(255) AS language,
    pg_catalog.obj_description(p.oid, 'pg_proc')::TEXT AS description
FROM pg_catalog.pg_proc p
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
LEFT JOIN pg_catalog.pg_language l  ON l.oid = p.prolang
WHERE n.nspname <> 'pg_catalog'
  AND n.nspname <> 'information_schema'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) IS NOT NULL
ORDER BY 1, 2, 4
$q_v96$,
        'DATABASE',
        0,
        0,
        NULL,
        9.60,
        10.99,
        'PG 9.6-10.x: Inventario de funciones con paralelismo y seguridad definer/invoker (fun_monthly_task)'
    ),

    -- Rango 4: PostgreSQL 11.00 - 18.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'funproc'),
        'funproc',
$q_v11$
SELECT
    current_database()::VARCHAR(255) AS db,
    n.nspname::VARCHAR(255) AS schema,
    p.proname::VARCHAR(255) AS name,
    pg_catalog.pg_get_function_result(p.oid)::TEXT AS result_data_type,
    pg_catalog.pg_get_function_arguments(p.oid)::TEXT AS argument_data_types,
    CASE p.prokind
        WHEN 'a' THEN 'agg'
        WHEN 'w' THEN 'window'
        WHEN 'p' THEN 'proc'
        ELSE 'func'
    END::VARCHAR(255) AS type,
    CASE
        WHEN p.provolatile = 'i' THEN 'immutable'
        WHEN p.provolatile = 's' THEN 'stable'
        WHEN p.provolatile = 'v' THEN 'volatile'
    END::VARCHAR(255) AS volatility,
    CASE
        WHEN p.proparallel = 'r' THEN 'restricted'
        WHEN p.proparallel = 's' THEN 'safe'
        WHEN p.proparallel = 'u' THEN 'unsafe'
    END::VARCHAR(255) AS parallel,
    pg_catalog.pg_get_userbyid(p.proowner)::VARCHAR(255) AS owner,
    CASE WHEN prosecdef THEN 'definer' ELSE 'invoker' END::VARCHAR(255) AS security,
    l.lanname::VARCHAR(255) AS language,
    pg_catalog.obj_description(p.oid, 'pg_proc')::TEXT AS description
FROM pg_catalog.pg_proc p
LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
LEFT JOIN pg_catalog.pg_language l  ON l.oid = p.prolang
WHERE n.nspname <> 'pg_catalog'
  AND n.nspname <> 'information_schema'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) IS NOT NULL
ORDER BY 1, 2, 4
$q_v11$,
        'DATABASE',
        0,
        0,
        NULL,
        11.00,
        18.99,
        'PG 11-18.x: Inventario completo de funciones y procedimientos almacenados prokind (fun_monthly_task)'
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

-- 5. Registrar Agenda Mensual (fun_monthly_task -> MONTHLY) para las 4 variantes de versión
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'funproc'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_monthly_task: Inventario mensual de funciones/procedimientos PG (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'MONTHLY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'funproc';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'funproc'
ORDER BY q.min_version;