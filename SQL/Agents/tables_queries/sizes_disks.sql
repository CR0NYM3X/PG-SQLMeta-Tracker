/* =========================================================================================
   DBA SQUAD: VANGUARD BLACK-OPS — TELEMETRÍA DE SISTEMA OPERATIVO (PUSH ZERO-TRUST)
   ARCHIVO : 21_psql_sizes_disks.sql
   TABLA   : psql.sizes_disks (Espacio en disco en GB — 01_collect_disks.sh / PULL)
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
    'sizes_disks',
    TRUE,
    'date_insert',
    TRUE,
    'Monitoreo diario de capacidad, espacio usado, disponible y porcentaje de discos en GB recolectado por 01_collect_disks.sh o consultas PULL',
    TRUE
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    partition_column     = EXCLUDED.partition_column,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar columnas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table
    FROM fdw.cat_target_tables
    WHERE target_schema = 'psql'
      AND target_table  = 'sizes_disks'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'size',           'INTEGER'),
    (2, 'used',           'INTEGER'),
    (3, 'avail',          'INTEGER'),
    (4, 'use_percentage', 'INTEGER'),
    (5, 'disk_name',      'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'sizes_disks';

-- 3. Aprovisionar tablas físicas, índices base y particiones en prttb.*
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'sizes_disks',
    p_verbose       => TRUE
);

-- 4. Blindaje de privilegios (Zero-Trust)
REVOKE ALL ON TABLE psql.sizes_disks     FROM PUBLIC;
REVOKE ALL ON TABLE psql.his_sizes_disks FROM PUBLIC;

-- 5. Metadatos de catálogo
COMMENT ON TABLE psql.sizes_disks IS
'Fotografía vigente de capacidad, espacio usado, disponible y porcentaje de discos en GB por servidor. Alimentada vía consolidación desde psql.his_sizes_disks.';

COMMENT ON TABLE psql.his_sizes_disks IS
'Histórico particionado (prttb.*) en modo Append-Only del espacio en disco recolectado por /Agents/collectors/01_collect_disks.sh o consultas PULL.';

COMMIT;