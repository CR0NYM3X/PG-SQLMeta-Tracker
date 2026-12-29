/* =========================================================================================
   MIGRACIÓN HOMOLOGADA: mysql.roles_edges (MySQL 8.0 -> 9.99)
   ARCHIVO GITHUB      : SQL/queries/mysql/10_mysql_roles_edges.sql
   NIVEL DE EJECUCIÓN  : SERVER (1 vez por instancia MySQL)
   MODO DE TABLA       : Histórica particionada (mysql.his_roles_edges en prttb) +
                         Fotografía vigente (mysql.roles_edges LOGGED)
   PRERREQUISITO MYSQL : GRANT SELECT ON mysql.role_edges TO '<usuario>'@'<host>';
========================================================================================= */

-- 1. Registrar Tabla Destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
)
VALUES (
    'mysql',
    'roles_edges',
    TRUE,
    TRUE,
    'MySQL 8.0+: Auditoría diaria de asignación de roles a usuarios y opción WITH_ADMIN_OPTION desde mysql.role_edges (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 5 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'mysql' AND target_table = 'roles_edges'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'from_host',         'VARCHAR(255)'),
    (2, 'from_user',         'VARCHAR(32)'),
    (3, 'to_host',           'VARCHAR(255)'),
    (4, 'to_user',           'VARCHAR(32)'),
    (5, 'with_admin_option', 'VARCHAR(1)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mysql' AND t.target_table = 'roles_edges';

-- 3. Aprovisionar Físicamente mysql.his_roles_edges (prttb.mysql_his_roles_edges_*) + mysql.roles_edges (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mysql',
    p_target_table  => 'roles_edges',
    p_verbose       => TRUE
);

-- 4. Registrar la Consulta en fdw.cat_queries (Columnas en minúsculas para pushdown limpio en mysql_fdw 1.2)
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
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mysql' AND target_table = 'roles_edges'),
    'mysql_roles_edges',
$q_roles$
SELECT
    from_host,
    from_user,
    to_host,
    to_user,
    with_admin_option
FROM mysql.role_edges
ORDER BY to_user, to_host, from_user, from_host
$q_roles$,
    'SERVER',
    0,
    0,
    NULL,
    '8.0',
    '9.99',
    'MySQL 8.0-9.x: Inventario diario de asignación de roles a usuarios desde mysql.role_edges'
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
    WHERE d.dbms_code = 'MYSQL' AND q.query_name = 'mysql_roles_edges'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Auditoría diaria de asignación de roles MySQL (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.dbms_code = 'MYSQL'
  AND q.query_name = 'mysql_roles_edges';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d                  ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt        ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'mysql_roles_edges'
ORDER BY q.min_version;
