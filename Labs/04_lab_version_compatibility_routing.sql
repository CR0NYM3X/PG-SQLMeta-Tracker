/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 04 : Compatibilidad Automática por Versiones de Motor (min_version / max_version)
   ARCHIVO GITHUB : labs/04_lab_version_compatibility_routing.sql
   MOTOR          : Normalizador fdw.fn_convert_versions y Resolutor fdw.fn_get_scheduled_queries
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   En infraestructuras empresariales reales conviven servidores heredados (legacy) junto con
   servidores modernos (por ejemplo, PostgreSQL 11 y PostgreSQL 16, o SQL Server 2012 y 2022).
   Las vistas de sistema y columnas cambian entre versiones mayores, por lo que una misma
   consulta SQL puede funcionar en un servidor nuevo y fallar por error de sintaxis en uno viejo.

   Este laboratorio demuestra cómo el framework resuelve este problema sin duplicar reglas:
   • Normalización Matemática (fdw.fn_convert_versions):
       Convierte cadenas de texto como '11.22', '16.4' o '15.0.4510.2' en números enteros
       comparables (BIGINT) con ancho fijo por segmento, evitando errores de comparación
       alfabética (donde '9.6' parecería mayor que '16.4' si se comparara como texto).
   • Enrutamiento por Rango (min_version / max_version):
       Permite registrar múltiples variantes bajo un mismo concepto funcional (query_name)
       separadas por su rango de versión compatible. El motor detecta la versión de cada
       servidor y le asigna automáticamente la variante exacta que le corresponde.

   2. COMPORTAMIENTO SIN DISCOVERY PREVIO (lvl_exec = 'SERVER' vs 'DATABASE')
   -----------------------------------------------------------------------------------------
   Este laboratorio está configurado con lvl_exec = 'SERVER' para ejecutarse de inmediato sin
   requerir sp_orchestrate_discovery previo:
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
   - Probarás primero la función fdw.fn_convert_versions() directamente para ver cómo convierte
     versiones de PostgreSQL y SQL Server a enteros BIGINT.
   - Registrarás 2 servidores de prueba con versiones distintas (PG 11.22 y PG 16.4) y 2
     variantes de consulta bajo el mismo query_name ('lab_version_routing_stats'):
     1) Variante Legacy  : min_version = '9.6'  y max_version = '12.99'
     2) Variante Moderna : min_version = '13.0' y max_version = '999'
   - Comprobarás que fdw.fn_get_scheduled_queries enruta automáticamente la variante Legacy al
     servidor 11.22 y la variante Moderna al servidor 16.4, sin cruzarlas ni generar errores.
   - Limpiarás todos los registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   ¡NINGUNO! Este laboratorio es 100% autocontenido y seguro de ejecutar tal como está, ya
   que utiliza dos IPs reservadas de documentación (198.51.100.10 y 198.51.100.11) para
   validar el motor de normalización y enrutamiento sin abrir conexiones de red reales.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (SERVIDORES Y VARIANTES DE VERSIÓN)
-- =========================================================================================
BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar una credencial ficticia aislada para los servidores del laboratorio
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_logins (auth_user, auth_password, description, is_active)
SELECT 'lab_version_user', '\x00'::BYTEA, 'Credencial ficticia Laboratorio 04 (Enrutamiento por versión)', TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM fdw.cat_logins WHERE auth_user = 'lab_version_user'
);

-- -----------------------------------------------------------------------------------------
-- PASO 2: Registrar 2 servidores PostgreSQL con distintas versiones en fdw.cat_servers
-- • Servidor A (198.51.100.10): Versión Legacy '11.22'
-- • Servidor B (198.51.100.11): Versión Moderna '16.4'
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_servers (
    id_dbms, id_credential, ip_server, port, default_db, server_version, environment, is_active
)
VALUES
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_credential FROM fdw.cat_logins WHERE auth_user = 'lab_version_user' LIMIT 1),
        '198.51.100.10'::INET, 5432, 'postgres', '11.22', 'PROD', TRUE
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_credential FROM fdw.cat_logins WHERE auth_user = 'lab_version_user' LIMIT 1),
        '198.51.100.11'::INET, 5432, 'postgres', '16.4',  'PROD', TRUE
    )
ON CONFLICT (ip_server, port) DO UPDATE
SET server_version = EXCLUDED.server_version,
    is_active      = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 3: Registrar tabla destino compartida para ambas variantes de versión
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'psql',
    'lab_version_stats',
    FALSE,
    FALSE,
    'Laboratorio 04: Tabla destino unificada para consultas multi-versión'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_active = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Registrar 2 variantes de la MISMA consulta ('lab_version_routing_stats')
-- Observa que ambas comparten el mismo id_dbms y query_name, pero tienen rangos de versión
-- disjuntos (la restricción uq_cat_queries_dbms_name_versions permite coexistir ambas).
-- -----------------------------------------------------------------------------------------

-- 4A. Variante LEGACY (Válida únicamente para PostgreSQL desde 9.6 hasta 12.99)
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_version_stats'),
    'lab_version_routing_stats',
    'SELECT ''LEGACY_PG_9_6_TO_12'' AS engine_variant, version() AS full_version',
    'SERVER',   -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '9.6',      -- Versión mínima soportada
    '12.99',    -- Versión máxima soportada
    'Laboratorio 04: Variante compatible con motores PostgreSQL 9.6 a 12.x'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query     = EXCLUDED.query,
    is_active = TRUE;

-- 4B. Variante MODERNA (Válida únicamente para PostgreSQL desde 13.0 hasta 999)
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_version_stats'),
    'lab_version_routing_stats',
    'SELECT ''MODERN_PG_13_PLUS'' AS engine_variant, version() AS full_version',
    'SERVER',   -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '13.0',     -- Versión mínima soportada
    '999',      -- Versión máxima soportada
    'Laboratorio 04: Variante optimizada para motores PostgreSQL 13.0 en adelante'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query     = EXCLUDED.query,
    is_active = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Asignar regla INCLUDE en ciclo 'DAILY' para ambos servidores en ambas variantes
-- (El motor descartará automáticamente la variante incompatible en cada servidor)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10,
       'Regla Lab 04 Enrutamiento Automático por Versión'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server IN ('198.51.100.10'::INET, '198.51.100.11'::INET)
 AND srv.port = 5432
WHERE q.query_name     = 'lab_version_routing_stats'
  AND sc.schedule_code = 'DAILY'
ON CONFLICT DO NOTHING;

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN DEL LABORATORIO Y VALIDACIÓN DE RESULTADOS
-- =========================================================================================

-- 1. VALIDACIÓN A: Probar el normalizador matemático fdw.fn_convert_versions()
--    Observa cómo las cadenas de versión se convierten en enteros BIGINT comparables
--    tanto para PostgreSQL ('PSQL') como para SQL Server ('MSSQL').
SELECT 'PSQL 9.6'          AS etiqueta, fdw.fn_convert_versions('PSQL', '9.6')          AS version_bigint
UNION ALL
SELECT 'PSQL 11.22'        AS etiqueta, fdw.fn_convert_versions('PSQL', '11.22')        AS version_bigint
UNION ALL
SELECT 'PSQL 12.99'        AS etiqueta, fdw.fn_convert_versions('PSQL', '12.99')        AS version_bigint
UNION ALL
SELECT 'PSQL 13.0'         AS etiqueta, fdw.fn_convert_versions('PSQL', '13.0')         AS version_bigint
UNION ALL
SELECT 'PSQL 16.4'         AS etiqueta, fdw.fn_convert_versions('PSQL', '16.4')         AS version_bigint
UNION ALL
SELECT 'MSSQL 11.0.7001.0' AS etiqueta, fdw.fn_convert_versions('MSSQL', '11.0.7001.0') AS version_bigint
UNION ALL
SELECT 'MSSQL 15.0.4510.2' AS etiqueta, fdw.fn_convert_versions('MSSQL', '15.0.4510.2') AS version_bigint;

-- 2. VALIDACIÓN B: Comprobar el enrutamiento automático en fdw.fn_get_scheduled_queries
--    Cruzamos el resultado con fdw.cat_servers y fdw.cat_queries para verificar qué variante
--    exacta seleccionó el motor para cada servidor:
--    • 198.51.100.10 (version = '11.22') -> Recibe únicamente la variante [9.6 - 12.99]
--    • 198.51.100.11 (version = '16.4')  -> Recibe únicamente la variante [13.0 - 999]
SELECT sq.id_server,
       sq.ip_server,
       s.server_version AS version_servidor,
       sq.id_query,
       sq.query_name,
       q.min_version,
       q.max_version,
       q.description    AS variante_seleccionada
FROM fdw.fn_get_scheduled_queries(
    p_run_date        => CURRENT_DATE,
    p_require_healthy => FALSE
) sq
JOIN fdw.cat_servers s ON s.id_server = sq.id_server
JOIN fdw.cat_queries q ON q.id_query  = sq.id_query
WHERE sq.query_name = 'lab_version_routing_stats'
ORDER BY sq.ip_server;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_version_routing_stats'
);

-- 2. Eliminar variantes de consulta y tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name = 'lab_version_routing_stats';

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_version_stats';

-- 3. Eliminar servidores ficticios y credencial de prueba
DELETE FROM fdw.cat_servers
WHERE ip_server IN ('198.51.100.10'::INET, '198.51.100.11'::INET)
  AND port = 5432;

DELETE FROM fdw.cat_logins
WHERE auth_user = 'lab_version_user';

COMMIT;
