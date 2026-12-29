-- =========================================================================================
-- ARCHIVO 4/7: psql.check_tls_connection (PG 8.00 -> 18.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'check_tls_connection',
    TRUE,
    TRUE,
    'PG: Auditoría diaria de cifrado TLS/SSL, versión y cipher de la sesión recolectora (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'check_tls_connection'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'pid',              'INTEGER'),
    (2,  'state',            'VARCHAR(900)'),
    (3,  'datname',          'VARCHAR(900)'),
    (4,  'ssl',              'BOOLEAN'),
    (5,  'version',          'VARCHAR(900)'),
    (6,  'cipher',           'VARCHAR(900)'),
    (7,  'backend_type',     'VARCHAR(900)'),
    (8,  'usename',          'VARCHAR(900)'),
    (9,  'client_addr',      'INET'),
    (10, 'application_name', 'TEXT'),
    (11, 'backend_start',    'TIMESTAMP'),
    (12, 'query_start',      'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'check_tls_connection';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'check_tls_connection',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'check_tls_connection'),
    'psql_check_tls_connection',
$q_tls_v8$
select
pg_sa.pid
,pg_sa.state
,datname
,pg_ssl.ssl
,pg_ssl.version
,pg_ssl.cipher
,pg_sa.backend_type
,pg_sa.usename
,pg_sa.client_addr
,application_name
,backend_start
,query_start
from pg_stat_ssl pg_ssl
LEFT JOIN pg_stat_activity AS pg_sa ON pg_ssl.pid = pg_sa.pid
where pg_sa.backend_type = 'client backend'
  AND pg_sa.pid = pg_backend_pid()
order by pg_ssl.ssl,pg_sa.usename;
$q_tls_v8$,
    'SERVER',
    0,
    0,
    NULL,
    8.00,
    18.99,
    'PG 8-18.x: Verificación diaria de conexión TLS/SSL y cipher (fun_daily_task)'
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

DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query FROM fdw.cat_queries q JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'psql_check_tls_connection'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task: psql_check_tls_connection (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL' AND q.query_name = 'psql_check_tls_connection';