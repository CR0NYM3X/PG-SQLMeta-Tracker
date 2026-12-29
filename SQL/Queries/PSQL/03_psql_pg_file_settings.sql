-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.pg_file_settings (RANGO DE VERSIÓN: PG 10.00 -> 18.99)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_pg_file_settings + Vigente psql.pg_file_settings)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'pg_file_settings',
    TRUE,
    TRUE,
    'PG: Auditoría diaria de directivas en archivos de configuración (postgresql.conf / auto.conf) y errores de parseo (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 8 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_file_settings'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'sourcefile',  'TEXT'),
    (2, 'sourceline',  'INTEGER'),
    (3, 'seqno',       'INTEGER'),
    (4, 'name',        'TEXT'),
    (5, 'setting',     'TEXT'),
    (6, 'applied',     'BOOLEAN'),
    (7, 'error',       'TEXT'),
    (8, 'uptime_psql', 'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'pg_file_settings';

-- 3. Aprovisionar Físicamente psql.his_pg_file_settings (particionada prttb.psql_his_pg_file_settings_*) + psql.pg_file_settings (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'pg_file_settings',
    p_verbose       => TRUE
);

-- 4. Registrar Consulta pg_file_settings usando Dollar-Quoting ($$)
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
    -- Rango Único: PostgreSQL 10.00 - 18.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_file_settings'),
        'pg_file_settings',
$q_fset_v10$
SELECT
    sourcefile::TEXT AS sourcefile,
    sourceline::INTEGER AS sourceline,
    seqno::INTEGER AS seqno,
    name::TEXT AS name,
    setting::TEXT AS setting,
    applied::BOOLEAN AS applied,
    error::TEXT AS error,
    pg_catalog.pg_postmaster_start_time()::TIMESTAMP AS uptime_psql
FROM pg_catalog.pg_file_settings
WHERE pg_catalog.pg_has_role(current_user, 'pg_read_all_settings', 'MEMBER')
ORDER BY seqno
$q_fset_v10$,
        'SERVER',
        0,
        0,
        NULL,
        10.00,
        18.99,
        'PG 10-18.x: Auditoría diaria de archivos de configuración pg_file_settings con guardia de permisos (fun_daily_task)'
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

-- 5. Registrar Agenda Diaria (fun_daily_task -> DAILY)
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'pg_file_settings'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_daily_task: Auditoría diaria pg_file_settings (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'pg_file_settings';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'pg_file_settings'
ORDER BY q.min_version;