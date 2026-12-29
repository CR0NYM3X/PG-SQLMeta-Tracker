-- =========================================================================================
-- ARCHIVO 3/6: psql.pg_stat_replication (PG 8.00 -> 18.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'pg_stat_replication',
    TRUE,
    TRUE,
    'PG: Monitoreo diario de nodos réplica conectados y estado de sincronización WAL (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_stat_replication'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'pid',              'INTEGER'),
    (2,  'usesysid',         'OID'),
    (3,  'usename',          'NAME'),
    (4,  'application_name', 'TEXT'),
    (5,  'client_addr',      'INET'),
    (6,  'client_hostname',  'TEXT'),
    (7,  'client_port',      'INTEGER'),
    (8,  'backend_start',    'TIMESTAMPTZ'),
    (9,  'state',            'TEXT'),
    (10, 'sync_state',       'TEXT'),
    (11, 'reply_time',       'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'pg_stat_replication';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'pg_stat_replication',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'pg_stat_replication'),
    'psql_pg_stat_replication',
$q_statrep_v8$
SELECT pid,usesysid,usename,application_name,client_addr,client_hostname,client_port,backend_start,state,sync_state,reply_time FROM pg_stat_replication;
$q_statrep_v8$,
    'SERVER',
    0,
    0,
    NULL,
    8.00,
    18.99,
    'PG 8-18.x: Monitoreo diario de réplicas conectadas en pg_stat_replication (fun_daily_task)'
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
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'psql_pg_stat_replication'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task: psql_pg_stat_replication (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL' AND q.query_name = 'psql_pg_stat_replication';