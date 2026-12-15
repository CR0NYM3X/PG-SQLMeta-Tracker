/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 08 : Consultas Parametrizadas Dinámicas y Contexto de Sesión Remota
   ARCHIVO GITHUB : labs/08_lab_dynamic_query_parameters.sql
   MOTORES        : PostgreSQL y SQL Server (Reutilización de Plantillas SQL sin Duplicación)
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   En la operación diaria de un DBA, es muy común necesitar la misma consulta de diagnóstico
   en decenas de servidores, pero ajustando su filtro o umbral dinámicamente según las
   características de cada instancia (por ejemplo: capturar parámetros críticos del motor,
   filtrar sesiones activas excluyendo el propio worker de monitoreo mediante su
   application_name / PROGRAM_NAME, o aplicar umbrales dinámicos basados en la capacidad
   de CPU/RAM del propio servidor destino).

   Si crearas una consulta distinta por cada umbral o servidor, llenarías fdw.cat_queries de
   código repetido imposible de mantener.

   Este laboratorio demuestra cómo diseñar CONSULTAS DINÁMICAS AUTO-ADAPTABLES:
   • Identificación Nativa de Sesión (Anti-Auto-Detección):
       El framework etiqueta sus conexiones remotas con 'Vanguard_BlackOps_Tracker' (en PG vía
       application_name y en SQL Server vía APP_NAME()). Tus consultas pueden usar ese valor
       para excluirse a sí mismas y no contaminar métricas de sesiones activas o bloqueos.
   • Parámetros Dinámicos del Motor en Tiempo de Ejecución:
       La consulta calcula dinámicamente sus propios umbrales leyendo la configuración viva
       del servidor remoto (ej. max_connections en PostgreSQL o max degree of parallelism /
       cost threshold for parallelism en SQL Server) sin hardcodear valores fijos.
   • Metadatos JSONB en fdw.cat_servers (custom_params / tags):
       Permite etiquetar servidores con atributos operativos (ej. {"tier": "CRITICAL",
       "max_workers": 2}) para gobernar su comportamiento sin tocar el código SQL.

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
   - Registrarás consultas dinámicas de nivel 'SERVER' para PostgreSQL y SQL Server que:
     1) Se auto-excluyen de la auditoría de sesiones usando application_name / APP_NAME().
     2) Leen dinámicamente parámetros vivos del motor remoto y calculan el porcentaje real
        de saturación de conexiones/recursos respecto al límite configurado en cada instancia.
   - Ejecutarás el orquestador bajo el ciclo 'ON_DEMAND' y validarás que cada servidor
     reporta sus parámetros reales y su estado de salud calculado al vuelo.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 3 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de PostgreSQL  : Reemplaza '192.0.2.10' y 5432 por tu servidor PG activo
                                   (o comenta ese bloque si solo tienes SQL Server).
   3) IP y Puerto de SQL Server  : Reemplaza '192.0.2.20' y 1433 por tu servidor MSSQL activo
                                   (o comenta ese bloque si solo tienes PostgreSQL).
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (METADATOS, CONSULTAS DINÁMICAS Y REGLAS)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar las tablas destino en el catálogo maestro (fdw.cat_target_tables)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES
    ('psql',  'lab_dynamic_health_params', TRUE, TRUE, 'Laboratorio 08: Parámetros dinámicos y saturación en PostgreSQL'),
    ('mssql', 'lab_dynamic_health_params', TRUE, TRUE, 'Laboratorio 08: Parámetros dinámicos y saturación en SQL Server')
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
    (1, 'instance_name',     'VARCHAR(128)'),
    (2, 'configured_limit',  'INT'),
    (3, 'current_external',  'INT'),
    (4, 'saturation_pct',    'NUMERIC(6,2)'),
    (5, 'dynamic_diagnosis', 'VARCHAR(100)'),
    (6, 'checked_at',        'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE (t.target_schema = 'psql'  AND t.target_table = 'lab_dynamic_health_params')
   OR (t.target_schema = 'mssql' AND t.target_table = 'lab_dynamic_health_params')
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3A: Consulta Dinámica para POSTGRESQL (lvl_exec = 'SERVER')
-- • Lee dinámicamente current_setting('max_connections') de cada servidor destino.
-- • Excluye las sesiones del propio orquestador (application_name NOT LIKE 'Vanguard_BlackOps%').
-- • Calcula el % real de ocupación y emite un diagnóstico dinámico al vuelo.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_dynamic_health_params'),
    'lab_pg_dynamic_saturation',
    $pgsql$
    WITH cfg AS (
        SELECT
            COALESCE(inet_server_addr()::TEXT, 'local-socket')::VARCHAR(128) AS instance_name,
            current_setting('max_connections')::INT AS max_conn
    ),
    act AS (
        SELECT COUNT(*)::INT AS ext_sessions
        FROM pg_stat_activity
        WHERE backend_type = 'client backend'
          AND COALESCE(application_name, '') NOT LIKE 'Vanguard_BlackOps%'
    )
    SELECT
        cfg.instance_name,
        cfg.max_conn AS configured_limit,
        act.ext_sessions AS current_external,
        ROUND((act.ext_sessions::NUMERIC / NULLIF(cfg.max_conn, 0)) * 100.0, 2) AS saturation_pct,
        CASE
            WHEN (act.ext_sessions::NUMERIC / NULLIF(cfg.max_conn, 0)) >= 0.85 THEN 'CRITICAL_SATURATION'
            WHEN (act.ext_sessions::NUMERIC / NULLIF(cfg.max_conn, 0)) >= 0.65 THEN 'WARNING_HIGH_LOAD'
            ELSE 'OPTIMAL_CAPACITY'
        END::VARCHAR(100) AS dynamic_diagnosis,
        clock_timestamp() AS checked_at
    FROM cfg CROSS JOIN act
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '10.0',
    '999',
    'Laboratorio 08: Calcula saturación dinámica leyendo max_connections y excluyendo el tracker'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 3B: Consulta Dinámica para SQL SERVER (lvl_exec = 'SERVER')
-- • Lee dinámicamente @@MAX_CONNECTIONS y @@SERVERNAME del servidor destino.
-- • Excluye las sesiones del propio orquestador (program_name NOT LIKE 'Vanguard_BlackOps%').
-- • Calcula el % real de uso de conexiones de usuario y clasifica el estado al vuelo.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'lab_dynamic_health_params'),
    'lab_mssql_dynamic_saturation',
    $tsql$
    WITH cfg AS (
        SELECT
            CAST(@@SERVERNAME AS VARCHAR(128)) AS instance_name,
            CAST(@@MAX_CONNECTIONS AS INT)     AS max_conn
    ),
    act AS (
        SELECT CAST(COUNT(*) AS INT) AS ext_sessions
        FROM sys.dm_exec_sessions
        WHERE is_user_process = 1
          AND ISNULL(program_name, '') NOT LIKE 'Vanguard_BlackOps%'
    )
    SELECT
        cfg.instance_name,
        cfg.max_conn AS configured_limit,
        act.ext_sessions AS current_external,
        CAST(ROUND((CAST(act.ext_sessions AS DECIMAL(10,2)) / NULLIF(cfg.max_conn, 0)) * 100.0, 2) AS DECIMAL(6,2)) AS saturation_pct,
        CAST(
            CASE
                WHEN (CAST(act.ext_sessions AS DECIMAL(10,2)) / NULLIF(cfg.max_conn, 0)) >= 0.85 THEN 'CRITICAL_SATURATION'
                WHEN (CAST(act.ext_sessions AS DECIMAL(10,2)) / NULLIF(cfg.max_conn, 0)) >= 0.65 THEN 'WARNING_HIGH_LOAD'
                ELSE 'OPTIMAL_CAPACITY'
            END AS VARCHAR(100)
        ) AS dynamic_diagnosis,
        SYSDATETIMEOFFSET() AS checked_at
    FROM cfg CROSS JOIN act
    $tsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '11.0',
    '999',
    'Laboratorio 08: Calcula saturación dinámica leyendo @@MAX_CONNECTIONS y excluyendo el tracker'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Asignar reglas de agenda bajo 'ON_DEMAND' (fdw.cat_query_schedules)
-- -----------------------------------------------------------------------------------------

-- 4A. [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por tu servidor PostgreSQL activo
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 08 PostgreSQL'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.10'::INET   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL
 AND srv.port      = 5432                 -- <--- [REEMPLAZAR] Puerto de tu servidor PostgreSQL
WHERE q.query_name     = 'lab_pg_dynamic_saturation'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- 4B. [REEMPLAZAR] Cambia '192.0.2.20' y 1433 por tu servidor SQL Server activo
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 08 SQL Server'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.20'::INET   -- <--- [REEMPLAZAR] IP de tu servidor SQL Server
 AND srv.port      = 1433                 -- <--- [REEMPLAZAR] Puerto de tu servidor SQL Server
WHERE q.query_name     = 'lab_mssql_dynamic_saturation'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Aprovisionar las tablas físicas (histórica particionada + fotografía vigente)
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'psql',  p_target_table => 'lab_dynamic_health_params', p_verbose => TRUE);
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'mssql', p_target_table => 'lab_dynamic_health_params', p_verbose => TRUE);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN DEL LABORATORIO Y VALIDACIÓN DE RESULTADOS
-- =========================================================================================

-- 1. Ejecutar el orquestador multi-hilo para el ciclo 'ON_DEMAND'
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- 2. VALIDACIÓN: Inspeccionar los parámetros dinámicos extraídos en cada servidor
SELECT 'POSTGRESQL' AS motor, ip_server, port, instance_name, configured_limit,
       current_external, saturation_pct, dynamic_diagnosis, checked_at
FROM psql.lab_dynamic_health_params
UNION ALL
SELECT 'SQLSERVER'  AS motor, ip_server, port, instance_name, configured_limit,
       current_external, saturation_pct, dynamic_diagnosis, checked_at
FROM mssql.lab_dynamic_health_params;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_dynamic_saturation', 'lab_mssql_dynamic_saturation')
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_dynamic_saturation', 'lab_mssql_dynamic_saturation')
);

-- 3. Eliminar consultas y definiciones de tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name IN ('lab_pg_dynamic_saturation', 'lab_mssql_dynamic_saturation');

DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE (target_schema = 'psql'  AND target_table = 'lab_dynamic_health_params')
       OR (target_schema = 'mssql' AND target_table = 'lab_dynamic_health_params')
);

DELETE FROM fdw.cat_target_tables
WHERE (target_schema = 'psql'  AND target_table = 'lab_dynamic_health_params')
   OR (target_schema = 'mssql' AND target_table = 'lab_dynamic_health_params');

-- 4. Eliminar políticas de particionamiento en prttb y tablas físicas creadas
DELETE FROM prttb.ctl_partition_policy
WHERE (target_schema = 'psql'  AND target_table = 'his_lab_dynamic_health_params')
   OR (target_schema = 'mssql' AND target_table = 'his_lab_dynamic_health_params');

DROP TABLE IF EXISTS psql.his_lab_dynamic_health_params CASCADE;
DROP TABLE IF EXISTS psql.lab_dynamic_health_params CASCADE;
DROP TABLE IF EXISTS mssql.his_lab_dynamic_health_params CASCADE;
DROP TABLE IF EXISTS mssql.lab_dynamic_health_params CASCADE;

COMMIT;
