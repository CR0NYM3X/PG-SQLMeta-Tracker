/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 03 : Jerarquía de Reglas (INCLUDE vs EXCLUDE) y Deduplicación de Ciclos
   ARCHIVO GITHUB : labs/03_lab_schedule_precedence_and_deduplication.sql
   MOTOR          : Motor de Agenda Determinista (fdw.fn_get_scheduled_queries)
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   En infraestructuras grandes es común tener reglas generales ("ejecuta esta consulta en
   todas las bases de datos diarias") combinadas con excepciones ("pero omite las bases de
   respaldo *_bak y temporales temp_*", "excepto ventas_bak en este servidor crítico").
   Además, cuando llega el día 1 del mes, una consulta configurada tanto en DAILY como en
   MONTHLY podría dispararse dos veces si el motor no tuviera protección contra duplicados.

Este laboratorio demuestra cómo fdw.fn_get_scheduled_queries resuelve ambos retos:
   • Regla de Lista Blanca (Default-Deny):
       El motor funciona bajo denegación por defecto: SIEMPRE debes registrar primero una
       regla 'INCLUDE' que habilite el universo base (por ejemplo, todas las BDs del servidor)
       antes de agregar reglas 'EXCLUDE'. Si registras únicamente un 'EXCLUDE' sin ningún
       'INCLUDE' activo para ese ciclo, el motor devolverá 0 tareas y no ejecutará nada.
       (El orden físico de inserción en la tabla no importa, pero ambos deben existir).
   • Puntaje de Especificidad (4 Leyes de Precedencia):
       - id_server específico   = +100 puntos
       - db_name exacto         = +50 puntos
       - db_pattern (ILIKE)     = +25 puntos
       - environment específico = +20 puntos
       Regla de Oro: Un EXCLUDE bloquea a un INCLUDE solo si su puntaje es mayor o igual
       (>=). Por lo tanto, un INCLUDE por nombre exacto (50 pts) siempre gana sobre un
       EXCLUDE por patrón (25 pts).
   • Deduplicación Automática de Ciclos:
       Si dos calendarios coinciden en la misma fecha (ej. DAILY + MONTHLY el día 1 de mes),
       el motor conserva únicamente 1 ejecución (la de mayor especificidad/prioridad).

   2. COMPORTAMIENTO SIN DISCOVERY PREVIO (lvl_exec = 'SERVER' vs 'DATABASE')
   -----------------------------------------------------------------------------------------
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
   * NOTA PARA ESTE LABORATORIO: Para que cualquier persona pueda probar esta lógica al
     instante sin depender de un servidor remoto encendido, este script crea un servidor de
     prueba (198.51.100.99) y siembra 4 bases de datos simuladas en fdw.cat_databases.

   3. ¿QUÉ VAS A LOGRAR AL COMPLETARLO?
   -----------------------------------------------------------------------------------------
   - Evaluarás 4 bases de datos candidatas: 'ventas_prod', 'ventas_bak', 'temp_reportes' y
     'nomina_bak'.
   - Verificarás que el motor:
     1) INCLUYE 'ventas_prod' (por la regla general).
     2) EXCLUYE 'nomina_bak' (bloqueada por el patrón '%_bak').
     3) EXCLUYE 'temp_reportes' (bloqueada por el patrón 'temp_%').
     4) RESCATA 'ventas_bak' (porque tiene un INCLUDE exacto que vence al EXCLUDE '%_bak').
     5) DEDUPLICA las tareas aunque se evalúe en una fecha donde coinciden DAILY y MONTHLY
        (ej. '2026-01-01'), entregando exactamente 2 filas únicas en lugar de 4.
   - Limpiarás todos los registros de prueba al finalizar sin dejar rastro.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   ¡NINGUNO! Este laboratorio es 100% autocontenido y seguro de ejecutar tal como está, ya
   que evalúa directamente el motor de reglas (fdw.fn_get_scheduled_queries) usando una IP
   reservada de documentación (198.51.100.99) sin abrir conexiones de red reales.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (ESCENARIO DE REGLAS Y BASES DE DATOS)
-- =========================================================================================
BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar una credencial y un servidor ficticio aislado para el laboratorio
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_logins (auth_user, auth_password, description, is_active)
SELECT 'lab_precedence_user', '\x00'::BYTEA, 'Credencial ficticia Laboratorio 03 (Solo evaluación de reglas)', TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM fdw.cat_logins WHERE auth_user = 'lab_precedence_user'
);

INSERT INTO fdw.cat_servers (
    id_dbms, id_credential, ip_server, port, default_db, server_version, environment, is_active
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_credential FROM fdw.cat_logins WHERE auth_user = 'lab_precedence_user' LIMIT 1),
    '198.51.100.99'::INET,
    5432,
    'postgres',
    '16.0',
    'PROD',
    TRUE
)
ON CONFLICT (ip_server, port) DO UPDATE
SET is_active = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 2: Simular el inventario de 4 bases de datos descubiertas en fdw.cat_databases
-- (Como la consulta será lvl_exec = 'DATABASE', el motor leerá estas 4 bases de datos)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_databases (ip_server, port, db_name, status, date_insert)
VALUES
    ('198.51.100.99'::INET, 5432, 'ventas_prod',   1, CURRENT_DATE + TIME '01:00:00'),
    ('198.51.100.99'::INET, 5432, 'ventas_bak',    1, CURRENT_DATE + TIME '01:00:00'),
    ('198.51.100.99'::INET, 5432, 'temp_reportes', 1, CURRENT_DATE + TIME '01:00:00'),
    ('198.51.100.99'::INET, 5432, 'nomina_bak',    1, CURRENT_DATE + TIME '01:00:00');

-- -----------------------------------------------------------------------------------------
-- PASO 3: Registrar tabla destino y consulta de prueba de nivel DATABASE
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'psql',
    'lab_precedence_dummy',
    FALSE,
    FALSE,
    'Laboratorio 03: Tabla lógica para evaluación de precedencia de agenda'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_active = TRUE;

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_precedence_dummy'),
    'lab_precedence_check',
    'SELECT current_database()',
    'DATABASE', -- Nivel DATABASE: evalúa reglas por cada base de datos del servidor
    '10.0',
    '999',
    'Laboratorio 03: Consulta de prueba para demostrar INCLUDE/EXCLUDE y deduplicación'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET is_active = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Configurar las 4 Reglas Competidoras en fdw.cat_query_schedules
-- -----------------------------------------------------------------------------------------

-- REGLA 1 (INCLUDE General - 100 pts): Ejecutar en TODAS las BDs del servidor todos los días (DAILY)
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, NULL, NULL, 100,
       'Regla 1: Incluir todas las BDs en ciclo DAILY'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv ON srv.ip_server = '198.51.100.99'::INET AND srv.port = 5432
WHERE q.query_name = 'lab_precedence_check' AND sc.schedule_code = 'DAILY'
ON CONFLICT DO NOTHING;

-- REGLA 2 (EXCLUDE Patrón - 125 pts): Excluir cualquier BD terminada en '_bak' en ciclo DAILY
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'EXCLUDE', srv.id_server, NULL, '%_bak', 50,
       'Regla 2: Excluir patrón %_bak (bloquea nomina_bak y ventas_bak por defecto)'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv ON srv.ip_server = '198.51.100.99'::INET AND srv.port = 5432
WHERE q.query_name = 'lab_precedence_check' AND sc.schedule_code = 'DAILY'
ON CONFLICT DO NOTHING;

-- REGLA 3 (EXCLUDE Patrón - 125 pts): Excluir cualquier BD que empiece con 'temp_' en ciclo DAILY
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'EXCLUDE', srv.id_server, NULL, 'temp_%', 50,
       'Regla 3: Excluir patrón temp_% (bloquea temp_reportes)'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv ON srv.ip_server = '198.51.100.99'::INET AND srv.port = 5432
WHERE q.query_name = 'lab_precedence_check' AND sc.schedule_code = 'DAILY'
ON CONFLICT DO NOTHING;

-- REGLA 4 (INCLUDE Exacto - 150 pts): Excepción puntual para 'ventas_bak' en ciclo DAILY
-- Como db_name exacto vale 50 pts (total 150 pts) y db_pattern vale 25 pts (total 125 pts),
-- esta regla VENCE al EXCLUDE '%_bak' únicamente para 'ventas_bak'.
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 'ventas_bak', NULL, 10,
       'Regla 4: Excepción puntual INCLUDE exacto para ventas_bak (gana sobre %_bak)'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv ON srv.ip_server = '198.51.100.99'::INET AND srv.port = 5432
WHERE q.query_name = 'lab_precedence_check' AND sc.schedule_code = 'DAILY'
ON CONFLICT DO NOTHING;

-- REGLA 5 (Prueba de Deduplicación de Ciclos): Asignar también el ciclo 'MONTHLY' (día 1)
-- Cuando consultemos un día 1 del mes, tanto DAILY como MONTHLY estarán activos al mismo tiempo,
-- pero el motor debe deduplicar y entregar solo 1 ejecución por base de datos válida.
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 'ventas_prod', NULL, 5,
       'Regla 5: Regla MONTHLY sobre ventas_prod para probar deduplicación en día 1 del mes'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv ON srv.ip_server = '198.51.100.99'::INET AND srv.port = 5432
WHERE q.query_name = 'lab_precedence_check' AND sc.schedule_code = 'MONTHLY'
ON CONFLICT DO NOTHING;

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN DEL LABORATORIO Y VALIDACIÓN DE RESULTADOS
-- =========================================================================================

-- 1. Inspeccionar la matriz legible de reglas configuradas en fdw.vw_query_schedules
SELECT id_query_schedule, query_name, schedule_code, rule_type,
       scope_environment, scope_server, scope_database, priority, description
FROM fdw.vw_query_schedules
WHERE query_name = 'lab_precedence_check'
ORDER BY schedule_code, rule_type DESC, priority ASC;

-- 2. VALIDACIÓN A (Precedencia INCLUDE vs EXCLUDE):
--    Evaluamos el resolutor de agenda para hoy.
--    RESULTADO ESPERADO (Exactamente 2 filas):
--    • 'ventas_bak'  -> APROBADA (Rescatada por el INCLUDE exacto de 150 pts frente a %_bak de 125 pts)
--    • 'ventas_prod' -> APROBADA (Incluida por la regla general DAILY)
--    • 'nomina_bak'  -> BLOQUEADA (Excluida por '%_bak')
--    • 'temp_reportes' -> BLOQUEADA (Excluida por 'temp_%')
SELECT id_server, ip_server, port, query_name, target_db_name, schedule_code, priority
FROM fdw.fn_get_scheduled_queries(
    p_run_date        => CURRENT_DATE,
    p_require_healthy => FALSE
)
WHERE query_name = 'lab_precedence_check'
ORDER BY target_db_name;

-- 3. VALIDACIÓN B (Deduplicación cuando coinciden 2 ciclos el mismo día):
--    Simulamos el día 1 de mes (ej. '2026-05-01'), donde disparan DAILY y MONTHLY a la vez.
--    RESULTADO ESPERADO: Siguen saliendo exactamente 2 filas (sin duplicar 'ventas_prod'),
--    conservando el ciclo MONTHLY (priority = 5) sobre DAILY (priority = 100).
--    (Nota: Asegúrate de que la fecha simulada esté dentro de una partición existente de
--     fdw.cat_databases o usa la fecha del día 1 del mes actual si ya tiene inventario).
SELECT id_server, ip_server, port, query_name, target_db_name, schedule_code, priority
FROM fdw.fn_get_scheduled_queries(
    p_run_date        => date_trunc('month', CURRENT_DATE)::DATE,
    p_require_healthy => FALSE
)
WHERE query_name = 'lab_precedence_check'
ORDER BY target_db_name;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_precedence_check'
);

-- 2. Eliminar consulta y tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name = 'lab_precedence_check';

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_precedence_dummy';

-- 3. Eliminar bases de datos simuladas, servidor ficticio y credencial de prueba
DELETE FROM fdw.cat_databases
WHERE ip_server = '198.51.100.99'::INET AND port = 5432;

DELETE FROM fdw.cat_servers
WHERE ip_server = '198.51.100.99'::INET AND port = 5432;

DELETE FROM fdw.cat_logins
WHERE auth_user = 'lab_precedence_user';

COMMIT;
