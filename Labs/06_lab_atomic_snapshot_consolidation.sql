/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 06 : Consolidación Atómica de Fotografía Vigente (keep_latest_snapshot = TRUE)
   ARCHIVO GITHUB : labs/06_lab_atomic_snapshot_consolidation.sql
   COMPONENTES    : fdw.fn_provision_target_table + fdw.sp_consolidate_latest_snapshot
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   Cuando recolectas métricas diarias de cientos o miles de servidores, los equipos de BI,
   dashboards ejecutivos y monitoreo necesitan consultar "el estado actual más reciente" sin
   tener que escanear millones de filas históricas ni filtrar por fechas máximas.
   Sin embargo, hacer un TRUNCATE tradicional antes de cargar datos tiene dos fallas graves:
   1) Deja la tabla en blanco (0 filas) mientras dura la recolección.
   2) Si un servidor estuvo apagado o en mantenimiento hoy, perdería sus últimos datos
      conocidos en el dashboard.

   Este laboratorio demuestra cómo keep_latest_snapshot = TRUE resuelve ambos problemas:
   • Arquitectura Dual (Histórica + Vigente):
       Al aprovisionar una tabla con keep_latest_snapshot = TRUE, el framework crea dos tablas:
       - <esquema>.his_<tabla> : Almacén histórico particionado (guarda todas las corridas).
       - <esquema>.<tabla>     : Fotografía vigente (solo conserva el último estado válido
                                 de cada servidor/instancia).
   • Refresco Granular por Servidor (Zero-Blanking):
       Cuando sp_consolidate_latest_snapshot se ejecuta tras una recolección, NO borra toda
       la tabla vigente: identifica únicamente los servidores que trajeron datos nuevos en esa
       corrida, reemplaza sus filas anteriores y CONSERVA INTACTOS los últimos datos válidos
       de cualquier servidor que no haya corrido o haya fallado ese día.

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
   - Aprovisionarás una tabla dual (psql.his_lab_snapshot_metrics + psql.lab_snapshot_metrics)
     con is_partitioned = TRUE y keep_latest_snapshot = TRUE.
   - Ejecutarás una Corrida 1 sobre dos servidores reales (o dos puertos/instancias PG) para
     poblar la fotografía inicial en ambos servidores.
   - Ejecutarás una Corrida 2 apuntando ÚNICAMENTE al Servidor A (simulando que el Servidor B
     estuvo offline o en ventana de mantenimiento).
   - Comprobarás que:
     1) psql.his_lab_snapshot_metrics conserva el historial completo (Corrida 1 + Corrida 2).
     2) psql.lab_snapshot_metrics (vigente) actualiza las métricas del Servidor A a la Corrida 2
        y MANTIENE INTACTAS las métricas del Servidor B de la Corrida 1 sin duplicarlas.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en las Secciones A y B y ajusta estos datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) Servidor A (PG activo)     : Reemplaza '192.0.2.10' y 5432 por un servidor PG registrado.
   3) Servidor B (PG activo)     : Reemplaza '192.0.2.11' y 5432 por un segundo servidor PG
                                   registrado en fdw.cat_servers (si solo tienes 1 servidor PG,
                                   puedes comentar los bloques del Servidor B o probar igual
                                   viendo cómo se actualiza el Servidor A sin duplicarse).
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (TABLA DUAL, CONSULTA Y AGENDA)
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
    'lab_snapshot_metrics',
    TRUE,   -- Crea tabla histórica particionada: psql.his_lab_snapshot_metrics
    TRUE,   -- Crea tabla de fotografía vigente:   psql.lab_snapshot_metrics
    'Laboratorio 06: Demostración de consolidación atómica de snapshot vigente'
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
    (1, 'metric_name',  'VARCHAR(50)'),
    (2, 'metric_value', 'BIGINT'),
    (3, 'captured_at',  'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'lab_snapshot_metrics'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3: Registrar consulta recolectora de métricas dinámicas (nivel SERVER)
-- Extrae el tamaño actual en bytes de la instancia y el conteo de sesiones activas.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_snapshot_metrics'),
    'lab_pg_snapshot_probe',
    $pgsql$
    SELECT
        'ACTIVE_CONNECTIONS'::VARCHAR(50) AS metric_name,
        COUNT(*)::BIGINT                  AS metric_value,
        clock_timestamp()                 AS captured_at
    FROM pg_stat_activity
    UNION ALL
    SELECT
        'TOTAL_DB_BYTES'::VARCHAR(50)     AS metric_name,
        SUM(pg_database_size(oid))::BIGINT AS metric_value,
        clock_timestamp()                 AS captured_at
    FROM pg_database
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '10.0',
    '999',
    'Laboratorio 06: Extrae 2 métricas dinámicas por servidor para validar snapshot vigente'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Asignar reglas de agenda bajo 'ON_DEMAND' para Servidor A y Servidor B
-- [REEMPLAZAR] Cambia '192.0.2.10' (Servidor A) y '192.0.2.11' (Servidor B) por tus IPs PG.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 06 Snapshot'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON (
       (srv.ip_server = '192.0.2.10'::INET AND srv.port = 5432) -- <--- [REEMPLAZAR] Servidor A
    OR (srv.ip_server = '192.0.2.11'::INET AND srv.port = 5432) -- <--- [REEMPLAZAR] Servidor B
     )
WHERE q.query_name     = 'lab_pg_snapshot_probe'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Aprovisionar las tablas físicas (psql.his_lab_snapshot_metrics + psql.lab_snapshot_metrics)
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'lab_snapshot_metrics',
    p_verbose       => TRUE
);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN EN 2 FASES Y VALIDACIÓN DE INMUTABILIDAD / SNAPSHOT VIGENTE
-- =========================================================================================

-- -----------------------------------------------------------------------------------------
-- CORRIDA 1: Recolección completa en AMBOS servidores (Servidor A + Servidor B)
-- -----------------------------------------------------------------------------------------
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- Inspeccionar fotografía vigente tras Corrida 1 (Deben aparecer 2 filas por cada servidor)
SELECT id_server, ip_server, port, metric_name, metric_value, captured_at, date_insert
FROM psql.lab_snapshot_metrics
ORDER BY ip_server, port, metric_name;


-- -----------------------------------------------------------------------------------------
-- CORRIDA 2: Recolección parcial ÚNICAMENTE sobre el Servidor A
-- (Simula que el Servidor B entró en mantenimiento o estuvo apagado durante esta corrida)
-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por tu Servidor A.
-- -----------------------------------------------------------------------------------------
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_server_ids            => ARRAY(
        SELECT id_server FROM fdw.cat_servers
        WHERE ip_server = '192.0.2.10'::INET AND port = 5432 -- <--- [REEMPLAZAR] Solo Servidor A
    ),
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- -----------------------------------------------------------------------------------------
-- VALIDACIÓN A: Tabla Vigente (psql.lab_snapshot_metrics)
-- RESULTADO ESPERADO:
-- • Servidor A tiene timestamp NUEVO (Corrida 2) y exactamente 2 filas (no duplicadas).
-- • Servidor B CONSERVA INTACTAS sus 2 filas con el timestamp de la Corrida 1 (no se borró).
-- -----------------------------------------------------------------------------------------
SELECT id_server, ip_server, port, metric_name, metric_value, captured_at, date_insert
FROM psql.lab_snapshot_metrics
ORDER BY ip_server, port, metric_name;

-- -----------------------------------------------------------------------------------------
-- VALIDACIÓN B: Tabla Histórica Particionada (psql.his_lab_snapshot_metrics)
-- RESULTADO ESPERADO:
-- • Servidor A tiene 4 filas en total (2 de la Corrida 1 + 2 de la Corrida 2).
-- • Servidor B tiene 2 filas (de la Corrida 1).
-- -----------------------------------------------------------------------------------------
SELECT ip_server, port, metric_name, COUNT(*) AS corridas_historicas,
       MIN(captured_at) AS primera_toma, MAX(captured_at) AS ultima_toma
FROM psql.his_lab_snapshot_metrics
GROUP BY ip_server, port, metric_name
ORDER BY ip_server, port, metric_name;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_pg_snapshot_probe'
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_pg_snapshot_probe'
);

-- 3. Eliminar consulta y definiciones de tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name = 'lab_pg_snapshot_probe';

DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE target_schema = 'psql' AND target_table = 'lab_snapshot_metrics'
);

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_snapshot_metrics';

-- 4. Eliminar política de particionamiento en prttb y tablas físicas creadas
DELETE FROM prttb.ctl_partition_policy
WHERE target_schema = 'psql' AND target_table = 'his_lab_snapshot_metrics';

DROP TABLE IF EXISTS psql.his_lab_snapshot_metrics CASCADE;
DROP TABLE IF EXISTS psql.lab_snapshot_metrics CASCADE;

COMMIT;
