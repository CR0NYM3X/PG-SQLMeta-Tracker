-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.pg_database (3 RANGOS DE VERSIÓN: PG 8.0 -> 18.99 | TAMAÑO EN MB)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_pg_database + Vigente psql.pg_database)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'pg_database',
    TRUE,
    TRUE,
    'PG: Inventario diario de bases de datos por instancia y tamaño normalizado en Megabytes (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 8 Columnas de Negocio Homologadas en fdw.cat_target_columns (sin unit_size; tamaño en size_mb)
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_database'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'name',         'VARCHAR(255)'),
    (2, 'owner',        'VARCHAR(255)'),
    (3, 'encoding',     'VARCHAR(255)'),
    (4, 'collate_name', 'VARCHAR(255)'),
    (5, 'ctype',        'VARCHAR(255)'),
    (6, 'size_mb',      'NUMERIC(14,2)'),
    (7, 'create_date',  'TIMESTAMPTZ'),
    (8, 'description',  'VARCHAR(500)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'pg_database';

-- 3. Aprovisionar Físicamente psql.his_pg_database (particionada prttb.psql_his_pg_database_*) + psql.pg_database (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'pg_database',
    p_verbose       => TRUE
);

-- 4. Registrar las 3 Versiones de la Consulta pg_database usando Dollar-Quoting ($$)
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
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_database'),
        'pg_database',
$q_db_v8$
SELECT
    d.datname::VARCHAR(255) AS name,
    pg_catalog.pg_get_userbyid(d.datdba)::VARCHAR(255) AS owner,
    pg_catalog.pg_encoding_to_char(d.encoding)::VARCHAR(255) AS encoding,
    NULL::VARCHAR(255) AS collate_name,
    NULL::VARCHAR(255) AS ctype,
    round((pg_catalog.pg_database_size(d.datname)::NUMERIC / 1048576.0), 2) AS size_mb,
    NULL::TIMESTAMPTZ AS create_date,
    NULL::VARCHAR(500) AS description
FROM pg_catalog.pg_database AS d
WHERE d.datname NOT IN ('template1', 'template0')
  AND d.dattablespace IN (
      SELECT oid FROM pg_catalog.pg_tablespace WHERE spcname IN ('pg_default', 'pg_global')
  )
ORDER BY d.datname
$q_db_v8$,
        'SERVER',
        0,
        0,
        NULL,
        8.00,
        8.99,
        'PG 8.x: Inventario diario de bases de datos y tamaño en MB (fun_daily_task)'
    ),

    -- Rango 2: PostgreSQL 9.00 - 10.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_database'),
        'pg_database',
$q_db_v9$
SELECT
    d.datname::VARCHAR(255) AS name,
    pg_catalog.pg_get_userbyid(d.datdba)::VARCHAR(255) AS owner,
    pg_catalog.pg_encoding_to_char(d.encoding)::VARCHAR(255) AS encoding,
    d.datcollate::VARCHAR(255) AS collate_name,
    d.datctype::VARCHAR(255) AS ctype,
    round((pg_catalog.pg_database_size(d.datname)::NUMERIC / 1048576.0), 2) AS size_mb,
    NULL::TIMESTAMPTZ AS create_date,
    pg_catalog.shobj_description(d.oid, 'pg_database')::VARCHAR(500) AS description
FROM pg_catalog.pg_database AS d
WHERE d.datname NOT IN ('template1', 'template0')
  AND d.dattablespace IN (
      SELECT oid FROM pg_catalog.pg_tablespace WHERE spcname IN ('pg_default', 'pg_global')
  )
ORDER BY d.datname
$q_db_v9$,
        'SERVER',
        0,
        0,
        NULL,
        9.00,
        10.99,
        'PG 9.0-10.x: Inventario diario de bases de datos con collate/ctype y tamaño en MB (fun_daily_task)'
    ),

    -- Rango 3: PostgreSQL 11.00 - 18.99 (unificado sin UNION ALL + validación segura de permisos Cloud/No-Superuser)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_database'),
        'pg_database',
$q_db_v11$
SELECT
    d.datname::VARCHAR(255) AS name,
    pg_catalog.pg_get_userbyid(d.datdba)::VARCHAR(255) AS owner,
    pg_catalog.pg_encoding_to_char(d.encoding)::VARCHAR(255) AS encoding,
    d.datcollate::VARCHAR(255) AS collate_name,
    d.datctype::VARCHAR(255) AS ctype,
    CASE
        WHEN pg_catalog.has_database_privilege(current_user, d.oid, 'CONNECT')
          OR pg_catalog.pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER')
        THEN round((pg_catalog.pg_database_size(d.datname)::NUMERIC / 1048576.0), 2)
        ELSE NULL
    END AS size_mb,
    CASE
        WHEN ts.spcname IN ('pg_default', 'pg_global')
         AND pg_catalog.pg_has_role(current_user, 'pg_read_server_files', 'MEMBER')
        THEN (pg_catalog.pg_stat_file('base/' || d.oid || '/PG_VERSION', true)).modification
        ELSE NULL
    END::TIMESTAMPTZ AS create_date,
    pg_catalog.shobj_description(d.oid, 'pg_database')::VARCHAR(500) AS description
FROM pg_catalog.pg_database AS d
LEFT JOIN pg_catalog.pg_tablespace AS ts ON ts.oid = d.dattablespace
WHERE d.datname NOT IN ('template1', 'template0')
ORDER BY d.datname
$q_db_v11$,
        'SERVER',
        0,
        0,
        NULL,
        11.00,
        18.99,
        'PG 11-18.x: Inventario diario completo de bases de datos, tamaño en MB y timestamp físico seguro (fun_daily_task)'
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
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'pg_database'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_daily_task: Inventario diario de bases de datos PG en MB (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'pg_database';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'pg_database'
ORDER BY q.min_version;