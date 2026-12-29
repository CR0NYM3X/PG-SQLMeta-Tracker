/* =========================================================================================
   DBA SQUAD: VANGUARD BLACK-OPS — TELEMETRÍA DE SISTEMA OPERATIVO (PUSH ZERO-TRUST)
   ARCHIVO : 24_psql_os_disk_io.sql
   TABLA   : psql.os_disk_io (Métricas de I/O lectura/escritura — 03_collect_resources_io.sh)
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
    'os_disk_io',
    TRUE,
    'date_insert',
    TRUE,
    'Métricas diarias de lectura/escritura (IOPS, KB/s, await y %util) por dispositivo físico recolectadas por 03_collect_resources_io.sh',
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
    (1, 'disk_name',        'VARCHAR(100)'),
    (2, 'reads_per_sec',    'NUMERIC(12,2)'),
    (3, 'writes_per_sec',   'NUMERIC(12,2)'),
    (4, 'read_kb_per_sec',  'NUMERIC(14,2)'),
    (5, 'write_kb_per_sec', 'NUMERIC(14,2)'),
    (6, 'await_ms',         'NUMERIC(10,2)'),
    (7, 'util_pct',         'NUMERIC(5,2)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'os_disk_io'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- 3. Aprovisionar tablas físicas, índices base y particiones en prttb.*
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'os_disk_io',
    p_verbose       => TRUE
);

-- 4. Blindaje de privilegios (Zero-Trust)
REVOKE ALL ON TABLE psql.os_disk_io     FROM PUBLIC;
REVOKE ALL ON TABLE psql.his_os_disk_io FROM PUBLIC;

-- 5. Metadatos de catálogo
COMMENT ON TABLE psql.os_disk_io IS
'Fotografía vigente de I/O (IOPS de lectura/escritura, KB/s, latencia await_ms y %util) por dispositivo físico. Alimentada vía consolidación desde psql.his_os_disk_io.';

COMMENT ON TABLE psql.his_os_disk_io IS
'Histórico particionado (prttb.*) en modo Append-Only de métricas de I/O de disco recolectadas por /Agents/collectors/03_collect_resources_io.sh.';

COMMIT;