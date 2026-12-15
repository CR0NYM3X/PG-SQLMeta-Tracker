/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 09 : Particionamiento Automático Histórico (prttb) y Retención sin Bloat
   ARCHIVO GITHUB : labs/09_lab_automated_historical_partitioning.sql
   COMPONENTES    : fdw.fn_provision_target_table + prttb.ctl_partition_policy
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   Cuando recolectas métricas operativas cada hora o cada día durante meses (tamaños de
   bases de datos, bloqueos, inventario de objetos o tiempos de respuesta), una tabla
   histórica plana crece sin control: los índices se degradan, las consultas lentas escanean
   millones de filas antiguas y borrar registros viejos con DELETE genera bloqueos largos,
   fragmentación (bloat) y avalanchas de archivos WAL.

   Este laboratorio demuestra cómo el motor resuelve el ciclo de vida histórico de forma
   declarativa y automática:
   • Aprovisionamiento Particionado (is_partitioned = TRUE):
       Al crear la tabla destino con is_partitioned = TRUE, fdw.fn_provision_target_table
       construye la tabla histórica (<esquema>.his_<tabla>) como tabla particionada nativa
       por rango sobre la columna date_insert y la registra en prttb.ctl_partition_policy.
   • Poda de Particiones (Partition Pruning):
       Cuando consultas un día o una semana específica, PostgreSQL descarta instantáneamente
       todas las demás particiones físicas sin leerlas de disco.
   • Retención y Purga en Milisegundos (Zero-Bloat Retention):
       En lugar de ejecutar DELETE masivos que dejan espacio muerto y saturan el autovacuum,
       la política de retención en prttb elimina particiones vencidas completas mediante
       DROP TABLE instantáneo, liberando espacio real al sistema operativo al instante.

   2. COMPORTAMIENTO SIN DISCOVERY PREVIO (lvl_exec = 'SERVER' vs 'DATABASE')
   -----------------------------------------------------------------------------------------
   Este laboratorio utiliza lvl_exec = 'SERVER' para ejecutarse de inmediato sin requerir
   sp_orchestrate_discovery previo:
   • Consultas de nivel SERVER (lvl_exec = 'SERVER'):
     NO requieren un descubrimiento previo de bases de datos ni dependen de fdw.cat_databases
     ni de fdw.cat_db_health. Toman la base de datos por defecto directamente desde
     fdw.cat_servers.default_db (o 'postgres' / 'master' si está vacía) y usan
     fdw.cat_servers.server_version (o el fallback '10.0' en PostgreSQL / '15.0' en SQL Server)
     para validar la compatibilidad de versión.
   • Consultas de nivel DATABASE (lvl_exec = 'DATABASE'):
     NO se ejecutan si nunca se ha corrido Discovery para ese servidor (devuelve 0 tareas), ya
     que aunque p_require_healthy => FALSE omite la revisión de salud del día (cat_server_health
     y cat_db_health), el motor sigue necesitando conocer qué bases de datos existen en
     fdw.cat_databases para poder iterar sobre ellas.

   3. ¿QUÉ VAS A LOGRAR AL COMPLETARLO?
   -----------------------------------------------------------------------------------------
   - Aprovisionarás una tabla histórica particionada (psql.his_lab_partition_metrics) y
     verificarás su política automática registrada en prttb.ctl_partition_policy.
   - Ejecutarás una recolección real hoy y además simularás registros históricos en particiones
     de meses anteriores para observar cómo PostgreSQL distribuye cada fila en su partición
     física exacta.
   - Comprobarás mediante EXPLAIN cómo funciona el Partition Pruning al filtrar por fecha,
     ajustarás la política de retención en prttb y ejecutarás el mantenimiento automático para
     purgar la partición antigua sin usar DELETE.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 2 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de PostgreSQL  : Reemplaza '192.0.2.10' y 5432 por tu servidor PG activo
                                   registrado en tu tabla fdw.cat_servers.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (TABLA PARTICIONADA, CONSULTA Y AGENDA)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar tabla destino con is_partitioned = TRUE y keep_latest_snapshot = TRUE
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'psql',
    'lab_partition_metrics',
    TRUE,   -- [CLAVE] Activa particionamiento nativo en prttb sobre psql.his_lab_partition_metrics
    TRUE,   -- Mantiene además la fotografía vigente en psql.lab_partition_metrics
    'Laboratorio 09: Demostración de particionamiento histórico automático y retención en prttb'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 2: Definir columnas exactas de retorno (fdw.cat_target_columns)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'db_name',      'VARCHAR(128)'),
    (2, 'size_bytes',   'BIGINT'),
    (3, 'num_backends', 'INT'),
    (4, 'captured_at',  'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'lab_partition_metrics'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3: Registrar consulta recolectora de estadísticas de bases de datos (nivel SERVER)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_partition_metrics'),
    'lab_pg_db_growth_history',
    $pgsql$
    SELECT
        datname::VARCHAR(128)              AS db_name,
        pg_database_size(oid)::BIGINT      AS size_bytes,
        numbackends::INT                   AS num_backends,
        clock_timestamp()                  AS captured_at
    FROM pg_stat_database
    WHERE datname IS NOT NULL
      AND datname NOT LIKE 'template%'
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '10.0',
    '999',
    'Laboratorio 09: Recolecta tamaño y conexiones por BD para almacenamiento histórico particionado'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Asignar regla de agenda bajo 'ON_DEMAND'
-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor PostgreSQL.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 09 Particionamiento'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.10'::INET   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL
 AND srv.port      = 5432                 -- <--- [REEMPLAZAR] Puerto de tu servidor PostgreSQL
WHERE q.query_name     = 'lab_pg_db_growth_history'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Aprovisionar tabla histórica particionada y registrar política en prttb
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'lab_partition_metrics',
    p_verbose       => TRUE
);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN, SIMULACIÓN HISTÓRICA, PARTITION PRUNING Y RETENCIÓN
-- =========================================================================================

-- 1. Inspeccionar la política creada automáticamente en prttb.ctl_partition_policy
SELECT policy_id, target_schema, target_table, partition_column,
       partition_interval, retention_periods, precreate_periods, is_active
FROM prttb.ctl_partition_policy
WHERE target_schema = 'psql'
  AND target_table  = 'his_lab_partition_metrics';

-- 2. Ejecutar la recolección real de HOY mediante el orquestador
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- 3. Simular datos históricos de hace 2 meses (para demostrar enrutamiento multi-partición
--    y posterior purga de retención sin tocar los datos de hoy)
--    [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor PostgreSQL.
DO $$
DECLARE
    v_old_date TIMESTAMPTZ := (CURRENT_DATE - INTERVAL '65 days');
BEGIN
    -- Asegurar que exista la partición física para hace 65 días en prttb
    PERFORM prttb.fn_ensure_partitions(
        p_target_schema => 'psql',
        p_target_table  => 'his_lab_partition_metrics',
        p_ref_date      => v_old_date::DATE
    );

    -- Insertar una fotografía histórica simulada de hace 65 días
    INSERT INTO psql.his_lab_partition_metrics (
        id_server, ip_server, port, db_name, size_bytes, num_backends, captured_at, date_insert
    )
    SELECT id_server, ip_server, port, db_name, size_bytes, num_backends, v_old_date, v_old_date
    FROM psql.lab_partition_metrics
    WHERE ip_server = '192.0.2.10'::INET AND port = 5432; -- <--- [REEMPLAZAR]
END;
$$;

-- 4. VALIDACIÓN A: Listar todas las particiones hijas físicas y cuántas filas tiene cada una
SELECT child.relname AS particion_fisica,
       pg_get_expr(child.relpartbound, child.oid) AS rango_particion,
       pg_size_pretty(pg_relation_size(child.oid)) AS tamano_fisico,
       (xpath('/row/cnt/text()', xml_to_plain_text(
           query_to_xml(format('SELECT count(*) AS cnt FROM %I.%I', ns.nspname, child.relname), false, true, '')
       )))[1]::TEXT::BIGINT AS filas_en_particion
FROM pg_inherits inh
JOIN pg_class parent ON parent.oid = inh.inhparent
JOIN pg_class child  ON child.oid  = inh.inhrelid
JOIN pg_namespace ns ON ns.oid     = parent.relnamespace
WHERE ns.nspname     = 'psql'
  AND parent.relname = 'his_lab_partition_metrics'
ORDER BY child.relname;

-- 5. VALIDACIÓN B: Demostrar Partition Pruning (Poda de Particiones) en el plan de ejecución
--    Observa en el EXPLAIN que PostgreSQL escanea ÚNICAMENTE la partición del mes actual
--    e ignora por completo las demás particiones históricas.
EXPLAIN (COSTS OFF)
SELECT db_name, size_bytes, num_backends, date_insert
FROM psql.his_lab_partition_metrics
WHERE date_insert >= date_trunc('month', CURRENT_DATE)
  AND date_insert <  date_trunc('month', CURRENT_DATE) + INTERVAL '1 month';

-- 6. VALIDACIÓN C: Probar la Retención Automática (Purga instantánea de partición vencida)
--    Configuramos retention_periods = 1 (conservar solo el periodo vigente y purgar lo anterior)
--    y ejecutamos el mantenimiento de prttb. La partición de hace 65 días desaparecerá al
--    instante mediante DROP TABLE sin generar bloat ni dead tuples.
UPDATE prttb.ctl_partition_policy
SET retention_periods = 1
WHERE target_schema = 'psql'
  AND target_table  = 'his_lab_partition_metrics';

CALL prttb.sp_maintain_partitions(
    p_target_schema => 'psql',
    p_target_table  => 'his_lab_partition_metrics',
    p_verbose       => TRUE
);

-- Confirmar que solo sobrevive la partición reciente y los datos de hoy siguen intactos
SELECT COUNT(*) AS filas_vigentes_hoy FROM psql.his_lab_partition_metrics;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_pg_db_growth_history'
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_pg_db_growth_history'
);

-- 3. Eliminar consulta y definiciones de tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name = 'lab_pg_db_growth_history';

DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE target_schema = 'psql' AND target_table = 'lab_partition_metrics'
);

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_partition_metrics';

-- 4. Eliminar política de particionamiento en prttb y tablas físicas creadas (padre e hijas)
DELETE FROM prttb.ctl_partition_policy
WHERE target_schema = 'psql' AND target_table = 'his_lab_partition_metrics';

DROP TABLE IF EXISTS psql.his_lab_partition_metrics CASCADE;
DROP TABLE IF EXISTS psql.lab_partition_metrics CASCADE;

COMMIT;
