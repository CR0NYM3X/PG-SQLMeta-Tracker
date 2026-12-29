/* =========================================================================================
   DBA SQUAD: VANGUARD BLACK-OPS — TELEMETRÍA DE SISTEMA OPERATIVO (PUSH ZERO-TRUST)
   ARCHIVO : 22_psql_os_server_info.sql
   TABLA   : psql.os_server_info (Ficha técnica / memoria técnica — 02_collect_os_info.sh)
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
    'os_server_info',
    TRUE,
    'date_insert',
    TRUE,
    'Ficha técnica y memoria técnica del servidor Linux (SO, kernel, CPU, RAM total, timezone) recolectada por 02_collect_os_info.sh',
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
    (1,  'hostname',       'VARCHAR(255)'),
    (2,  'primary_ip',     'VARCHAR(64)'),
    (3,  'os_name',        'VARCHAR(255)'),
    (4,  'os_version',     'VARCHAR(100)'),
    (5,  'kernel',         'VARCHAR(150)'),
    (6,  'architecture',   'VARCHAR(50)'),
    (7,  'cpu_model',      'VARCHAR(255)'),
    (8,  'cpu_sockets',    'INTEGER'),
    (9,  'cpu_cores',      'INTEGER'),
    (10, 'cpu_threads',    'INTEGER'),
    (11, 'mem_total_mb',   'INTEGER'),
    (12, 'swap_total_mb',  'INTEGER'),
    (13, 'uptime_days',    'NUMERIC(10,2)'),
    (14, 'timezone',       'VARCHAR(100)'),
    (15, 'local_datetime', 'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'os_server_info'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- 3. Aprovisionar tablas físicas, índices base y particiones en prttb.*
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'os_server_info',
    p_verbose       => TRUE
);

-- 4. Blindaje de privilegios (Zero-Trust)
REVOKE ALL ON TABLE psql.os_server_info     FROM PUBLIC;
REVOKE ALL ON TABLE psql.his_os_server_info FROM PUBLIC;

-- 5. Metadatos de catálogo
COMMENT ON TABLE psql.os_server_info IS
'Fotografía vigente de la ficha técnica y memoria técnica del servidor Linux (SO, kernel, arquitectura, CPUs, RAM total, uptime y timezone). Alimentada vía consolidación desde psql.his_os_server_info.';

COMMENT ON TABLE psql.his_os_server_info IS
'Histórico particionado (prttb.*) en modo Append-Only de la ficha técnica del servidor Linux recolectada por /Agents/collectors/02_collect_os_info.sh.';

COMMIT;