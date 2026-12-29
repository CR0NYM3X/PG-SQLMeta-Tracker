/* =========================================================================================
   DBA SQUAD: VANGUARD BLACK-OPS — TELEMETRÍA DE SISTEMA OPERATIVO (PUSH ZERO-TRUST)
   ARCHIVO : 23_psql_os_resources.sql
   TABLA   : psql.os_resources (CPU, Load Average, RAM, Swap y procesos — 03_collect_resources_io.sh)
   MODO    : keep_latest_snapshot = TRUE + is_partitioned = TRUE (Maestra en psql,
             particiones en prttb.*)
========================================================================================= */

BEGIN;

-- 1. Registrar tabla destino en fdw.cat_target_tables
INSERT INTO fdw.cat_target_tables (
    target_schema,
    target_table,
    is_partitioned,
    partition_column,
    keep_latest_snapshot,
    description,
    is_active
) VALUES (
    'psql',
    'os_resources',
    TRUE,
    'date_insert',
    TRUE,
    'Telemetría diaria de CPU, Load Average, memoria RAM disponible/usada, Swap y procesos recolectada por 03_collect_resources_io.sh',
    TRUE
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    partition_column     = EXCLUDED.partition_column,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar columnas en fdw.cat_target_columns
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'load_1m',          'NUMERIC(8,2)'),
    (2,  'load_5m',          'NUMERIC(8,2)'),
    (3,  'load_15m',         'NUMERIC(8,2)'),
    (4,  'cpu_usage_pct',    'NUMERIC(5,2)'),
    (5,  'cpu_iowait_pct',   'NUMERIC(5,2)'),
    (6,  'mem_total_mb',     'INTEGER'),
    (7,  'mem_used_mb',      'INTEGER'),
    (8,  'mem_available_mb', 'INTEGER'),
    (9,  'mem_use_pct',      'NUMERIC(5,2)'),
    (10, 'swap_total_mb',    'INTEGER'),
    (11, 'swap_used_mb',     'INTEGER'),
    (12, 'total_procs',      'INTEGER'),
    (13, 'running_procs',    'INTEGER'),
    (14, 'zombie_procs',     'INTEGER')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'os_resources'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- 3. Aprovisionar tablas físicas, índices base y particiones en prttb.*
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'os_resources',
    p_verbose       => TRUE
);

-- 4. Blindaje de privilegios (Zero-Trust)
REVOKE ALL ON TABLE psql.os_resources     FROM PUBLIC;
REVOKE ALL ON TABLE psql.his_os_resources FROM PUBLIC;

-- 5. Metadatos de catálogo
COMMENT ON TABLE psql.os_resources IS
'Fotografía vigente de CPU (usage/iowait), Load Average, memoria RAM (total/used/available), Swap y conteo de procesos por servidor. Alimentada vía consolidación desde psql.his_os_resources.';

COMMENT ON TABLE psql.his_os_resources IS
'Histórico particionado (prttb.*) en modo Append-Only de uso de CPU, memoria y procesos recolectado por /Agents/collectors/03_collect_resources_io.sh.';

COMMIT;