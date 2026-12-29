-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.pg_stat_database (3 RANGOS DE VERSIÓN: PG 8.0 -> 18.99)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_pg_stat_database + Vigente psql.pg_stat_database)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'pg_stat_database',
    TRUE,
    TRUE,
    'PG: Estadísticas diarias de actividad, transacciones, cache hit, archivos temporales y deadlocks por BD (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 15 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_stat_database'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'datname',       'VARCHAR(255)'),
    (2,  'numbackends',   'INTEGER'),
    (3,  'xact_commit',   'BIGINT'),
    (4,  'xact_rollback', 'BIGINT'),
    (5,  'blks_read',     'BIGINT'),
    (6,  'blks_hit',      'BIGINT'),
    (7,  'tup_returned',  'BIGINT'),
    (8,  'tup_fetched',   'BIGINT'),
    (9,  'tup_inserted',  'BIGINT'),
    (10, 'tup_updated',   'BIGINT'),
    (11, 'tup_deleted',   'BIGINT'),
    (12, 'conflicts',     'BIGINT'),
    (13, 'temp_files',    'BIGINT'),
    (14, 'temp_bytes',    'BIGINT'),
    (15, 'deadlocks',     'BIGINT')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'pg_stat_database';

-- 3. Aprovisionar Físicamente psql.his_pg_stat_database (particionada prttb.psql_his_pg_stat_database_*) + psql.pg_stat_database (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'pg_stat_database',
    p_verbose       => TRUE
);

-- 4. Registrar las 3 Versiones de la Consulta pg_stat_database usando Dollar-Quoting ($$)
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
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_stat_database'),
        'pg_stat_database',
$q_statdb_v8$
SELECT
    datname::VARCHAR(255) AS datname,
    numbackends::INTEGER AS numbackends,
    xact_commit::BIGINT AS xact_commit,
    xact_rollback::BIGINT AS xact_rollback,
    blks_read::BIGINT AS blks_read,
    blks_hit::BIGINT AS blks_hit,
    NULL::BIGINT AS tup_returned,
    NULL::BIGINT AS tup_fetched,
    NULL::BIGINT AS tup_inserted,
    NULL::BIGINT AS tup_updated,
    NULL::BIGINT AS tup_deleted,
    NULL::BIGINT AS conflicts,
    NULL::BIGINT AS temp_files,
    NULL::BIGINT AS temp_bytes,
    NULL::BIGINT AS deadlocks
FROM pg_catalog.pg_stat_database
WHERE datname NOT IN ('template1', 'template0')
ORDER BY datname
$q_statdb_v8$,
        'SERVER',
        0,
        0,
        NULL,
        8.00,
        8.99,
        'PG 8.x: Estadísticas diarias de transacciones y bloques por base de datos (fun_daily_task)'
    ),

    -- Rango 2: PostgreSQL 9.00 - 9.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_stat_database'),
        'pg_stat_database',
$q_statdb_v9$
SELECT
    datname::VARCHAR(255) AS datname,
    numbackends::INTEGER AS numbackends,
    xact_commit::BIGINT AS xact_commit,
    xact_rollback::BIGINT AS xact_rollback,
    blks_read::BIGINT AS blks_read,
    blks_hit::BIGINT AS blks_hit,
    tup_returned::BIGINT AS tup_returned,
    tup_fetched::BIGINT AS tup_fetched,
    tup_inserted::BIGINT AS tup_inserted,
    tup_updated::BIGINT AS tup_updated,
    tup_deleted::BIGINT AS tup_deleted,
    conflicts::BIGINT AS conflicts,
    NULL::BIGINT AS temp_files,
    NULL::BIGINT AS temp_bytes,
    NULL::BIGINT AS deadlocks
FROM pg_catalog.pg_stat_database
WHERE datname NOT IN ('template1', 'template0')
ORDER BY datname
$q_statdb_v9$,
        'SERVER',
        0,
        0,
        NULL,
        9.00,
        9.99,
        'PG 9.x: Estadísticas diarias de actividad, tuplas y conflictos por BD (fun_daily_task)'
    ),

    -- Rango 3: PostgreSQL 10.00 - 18.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_stat_database'),
        'pg_stat_database',
$q_statdb_v10$
SELECT
    datname::VARCHAR(255) AS datname,
    numbackends::INTEGER AS numbackends,
    xact_commit::BIGINT AS xact_commit,
    xact_rollback::BIGINT AS xact_rollback,
    blks_read::BIGINT AS blks_read,
    blks_hit::BIGINT AS blks_hit,
    tup_returned::BIGINT AS tup_returned,
    tup_fetched::BIGINT AS tup_fetched,
    tup_inserted::BIGINT AS tup_inserted,
    tup_updated::BIGINT AS tup_updated,
    tup_deleted::BIGINT AS tup_deleted,
    conflicts::BIGINT AS conflicts,
    temp_files::BIGINT AS temp_files,
    temp_bytes::BIGINT AS temp_bytes,
    deadlocks::BIGINT AS deadlocks
FROM pg_catalog.pg_stat_database
WHERE datname NOT IN ('template1', 'template0')
ORDER BY datname
$q_statdb_v10$,
        'SERVER',
        0,
        0,
        NULL,
        10.00,
        18.99,
        'PG 10-18.x: Estadísticas diarias completas incluyendo temp_files, temp_bytes y deadlocks (fun_daily_task)'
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

-- 5. Registrar Agenda Diaria (fun_daily_task -> DAILY) para las 3 variantes de versión
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'pg_stat_database'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_daily_task: Estadísticas diarias pg_stat_database (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'pg_stat_database';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'pg_stat_database'
ORDER BY q.min_version;