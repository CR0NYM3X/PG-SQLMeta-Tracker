/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 10 : Diagnóstico Forense de Fallos, Servidores sin Alcance y Reintento
                    Idempotente en el Mismo Día (Cero Duplicados)
   ARCHIVO GITHUB : labs/10_lab_incident_recovery_and_idempotent_rerun.sql
   COMPONENTES    : fdw.vw_job_tasks + fdw.vw_log_exec_query + fdw.sp_orchestrate_remote_tasks
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   En un entorno productivo real con cientos de servidores, una corrida diaria rara vez es
   100% perfecta al primer intento: un servidor puede estar sin alcance de red (firewall o
   reinicio), una consulta puede fallar por un esquema nuevo o permiso faltante, o un proceso
   puede cortarse por latencia.

   Cuando eso ocurre, el DBA necesita responder 3 preguntas en segundos y ejecutar un segundo
   intento seguro en el mismo día:
   1) ¿Qué falló exactamente (servidor sin alcance, error SQL o proceso abortado)?
   2) ¿Cómo relanzo ÚNICAMENTE el servidor o la consulta fallida sin volver a ejecutar los
      cientos de servidores que ya terminaron en 'SUCCESS'?
   3) Si hago un segundo intento en el mismo día, ¿cómo garantizo que la tabla vigente NO
      duplique la información recolectada previamente?

   Este laboratorio demuestra el ciclo completo de recuperación operativa:
   • Caja Negra Forense (fdw.vw_job_tasks y fdw.vw_log_exec_query):
       Aísla cada fallo por servidor, base de datos, consulta y etapa, capturando el error
       nativo exacto mientras mantiene las credenciales enmascaradas ('*********').
   • Reintento Quirúrgico Dirigido (p_server_ids y p_query_names):
       Permite re-ejecutar en el mismo día exclusivamente el subconjunto fallido (una consulta
       específica, un servidor específico o ambos) sin tocar las tareas ya exitosas.
   • Idempotencia en el Mismo Día (keep_latest_snapshot = TRUE):
       Cuando ocurre el segundo intento en el mismo día, sp_consolidate_latest_snapshot
       reemplaza atómicamente la fotografía vigente del servidor/consulta reintentado y
       conserva intacta la de los demás, garantizando CERO registros duplicados.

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
   - Provocarás 3 escenarios reales simultáneos en la Corrida 1 (bajo ciclo 'ON_DEMAND'):
     1) Servidor SIN ALCANCE ('198.51.100.250:5432') -> Fallará por red inalcanzable.
     2) Consulta ROTA ('lab_pg_broken_query') en tu servidor activo -> Fallará por objeto
        SQL inexistente.
     3) Consulta SANA ('lab_pg_healthy_query') en tu servidor activo -> Terminará en SUCCESS.
   - Diagnosticarás los errores usando los reportes forenses de fdw.vw_job_tasks,
     fdw.vw_log_exec_query y fdw.jobs.
   - Repararás la consulta rota y ejecutarás un SEGUNDO INTENTO EN EL MISMO DÍA dirigido
     exclusivamente a 'lab_pg_broken_query' (p_query_names => ARRAY['lab_pg_broken_query']).
   - Comprobarás que:
     * 'lab_pg_healthy_query' NO se volvió a ejecutar en el segundo intento.
     * 'lab_pg_broken_query' pasó a 'SUCCESS' en el segundo intento.
     * La tabla vigente (psql.lab_incident_recovery) contiene exactamente 2 filas limpias
       (1 de cada consulta), sin ningún duplicado tras correr dos veces el mismo día.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 2 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de PostgreSQL  : Reemplaza '192.0.2.10' y 5432 por tu servidor PG activo
                                   registrado en tu tabla fdw.cat_servers.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (SERVIDOR SIN ALCANCE + QUERYS SANA Y ROTA)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar servidor ficticio SIN ALCANCE DE RED ('198.51.100.250:5432')
-- Simula un host apagado o bloqueado por firewall que fallará en la Corrida 1.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_logins (auth_user, auth_password, description, is_active)
SELECT
    'lab_unreachable_user',
    pgp_sym_encrypt('ClaveSimuladaLab10!', current_setting('fdw.vault_key')),
    'Credencial ficticia Laboratorio 10 (Servidor sin alcance)',
    TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM fdw.cat_logins WHERE auth_user = 'lab_unreachable_user'
);

INSERT INTO fdw.cat_servers (
    id_dbms, id_credential, ip_server, port, default_db, environment, is_active
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_credential FROM fdw.cat_logins WHERE auth_user = 'lab_unreachable_user' LIMIT 1),
    '198.51.100.250'::INET,
    5432,
    'postgres',
    'PROD',
    TRUE
)
ON CONFLICT (ip_server, port) DO UPDATE
SET is_active = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 2: Registrar tabla destino dual con keep_latest_snapshot = TRUE (Anti-Duplicados)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'psql',
    'lab_incident_recovery',
    TRUE,   -- Guarda historial de todos los intentos en psql.his_lab_incident_recovery
    TRUE,   -- [CLAVE] Garantiza fotografía vigente única sin duplicados en el mismo día
    'Laboratorio 10: Validación de fallos, reintentos quirúrgicos e idempotencia diaria'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 3: Definir columnas exactas de retorno (fdw.cat_target_columns)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'query_tag',   'VARCHAR(60)'),
    (2, 'detail_text', 'VARCHAR(150)'),
    (3, 'captured_at', 'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'lab_incident_recovery'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 4A: Registrar consulta SANA ('lab_pg_healthy_query')
-- Terminará bien en la Corrida 1 y NO debe volver a ejecutarse en el segundo intento.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_incident_recovery'),
    'lab_pg_healthy_query',
    $pgsql$
    SELECT
        'HEALTHY_QUERY_OK'::VARCHAR(60) AS query_tag,
        ('Recolectado en Corrida 1 sobre BD: ' || current_database())::VARCHAR(150) AS detail_text,
        clock_timestamp() AS captured_at
    $pgsql$,
    'SERVER',
    '10.0',
    '999',
    'Laboratorio 10: Consulta sana testigo de idempotencia'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4B: Registrar consulta CON ERROR SQL ('lab_pg_broken_query')
-- Fallará en la Corrida 1 porque consulta una tabla inexistente.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_incident_recovery'),
    'lab_pg_broken_query',
    $pgsql$
    SELECT
        'BROKEN_QUERY'::VARCHAR(60)         AS query_tag,
        columna_que_no_existe::VARCHAR(150) AS detail_text,
        clock_timestamp()                   AS captured_at
    FROM esquema_inexistente_lab10.tabla_fantasma
    $pgsql$,
    'SERVER',
    '10.0',
    '999',
    'Laboratorio 10: Consulta con falla SQL controlada para prueba de diagnóstico y reintento'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Asignar reglas de agenda bajo 'ON_DEMAND'
-- • Tu servidor activo correrá ambas consultas (1 sana + 1 rota).
-- • El servidor sin alcance ('198.51.100.250') correrá la consulta sana (fallará por red).
-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por tu servidor PostgreSQL activo.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 10 Servidor Activo'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.10'::INET   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL activo
 AND srv.port      = 5432                 -- <--- [REEMPLAZAR] Puerto de tu servidor PostgreSQL activo
WHERE q.query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query')
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 10 Servidor Sin Alcance'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '198.51.100.250'::INET
 AND srv.port      = 5432
WHERE q.query_name     = 'lab_pg_healthy_query'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 6: Aprovisionar tablas físicas (histórica particionada + fotografía vigente)
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'lab_incident_recovery',
    p_verbose       => TRUE
);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: CORRIDA 1 (FALLOS), DIAGNÓSTICO FORENSE Y SEGUNDO INTENTO IDEMPOTENTE
-- =========================================================================================

-- -----------------------------------------------------------------------------------------
-- FASE 1: Ejecutar Corrida 1 (1 tarea SUCCESS y 2 tareas FAILED por distintas causas)
-- -----------------------------------------------------------------------------------------
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- -----------------------------------------------------------------------------------------
-- FASE 2: Tablero de Diagnóstico Forense (Detectar servidores sin alcance y querys rotas)
-- -----------------------------------------------------------------------------------------

-- 2A. Resumen de errores del último Job: Identifica de un vistazo qué falló y por qué
SELECT task_id, job_id, ip_server, port, query_name, task_status, duration_sec, error_log
FROM fdw.vw_job_tasks
WHERE query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query')
ORDER BY task_id DESC;

-- 2B. Bitácora técnica detallada (fdw.vw_log_exec_query):
--     Muestra el error exacto del motor remoto y verifica que las credenciales en query_exec
--     están protegidas/enmascaradas como '*********'.
SELECT id, ip_server, port, query_name, status, rows_affected, duration_sec, error_detail, query_exec
FROM fdw.vw_log_exec_query
WHERE query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query')
ORDER BY id DESC;

-- 2C. Estado actual de la fotografía vigente tras Corrida 1 (Solo contiene la fila sana)
SELECT id_server, ip_server, port, query_tag, detail_text, captured_at
FROM psql.lab_incident_recovery;

-- -----------------------------------------------------------------------------------------
-- FASE 3: Reparar la consulta fallida y ejecutar SEGUNDO INTENTO EN EL MISMO DÍA
-- -----------------------------------------------------------------------------------------

-- 3A. Corregir el SQL de 'lab_pg_broken_query' en el catálogo
UPDATE fdw.cat_queries
SET query = $pgsql$
    SELECT
        'REPAIRED_QUERY_RUN2'::VARCHAR(60) AS query_tag,
        ('Recuperada en segundo intento del dia: ' || version())::VARCHAR(150) AS detail_text,
        clock_timestamp() AS captured_at
    $pgsql$
WHERE query_name = 'lab_pg_broken_query';

-- 3B. Lanzar SEGUNDO INTENTO QUIRÚRGICO EN EL MISMO DÍA
--     Observa los filtros clave:
--     • p_server_ids  => Apunta solo al servidor sano recuperado (ignora el host sin alcance).
--     • p_query_names => Apunta solo a 'lab_pg_broken_query' (NO vuelve a correr la sana).
--     [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por tu servidor PostgreSQL activo.
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_server_ids            => ARRAY(
        SELECT id_server FROM fdw.cat_servers
        WHERE ip_server = '192.0.2.10'::INET AND port = 5432 -- <--- [REEMPLAZAR]
    ),
    p_query_names           => ARRAY['lab_pg_broken_query'],
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- -----------------------------------------------------------------------------------------
-- FASE 4: Auditoría Final de Cero-Duplicados e Idempotencia en el Mismo Día
-- -----------------------------------------------------------------------------------------

-- 4A. Conteo de ejecuciones por consulta y estado en fdw.vw_log_exec_query:
--     • lab_pg_healthy_query -> 1 SUCCESS (en servidor activo) + 1 FAILED (en servidor sin alcance).
--     • lab_pg_broken_query  -> 1 FAILED (Corrida 1) + 1 SUCCESS (Segundo intento del día).
SELECT ip_server, query_name, status, COUNT(*) AS intentos, MAX(end_time) AS ultima_ejecucion
FROM fdw.vw_log_exec_query
WHERE query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query')
GROUP BY ip_server, query_name, status
ORDER BY ip_server, query_name, status;

-- 4B. VALIDACIÓN DE CERO DUPLICADOS EN LA TABLA VIGENTE (psql.lab_incident_recovery):
--     Aunque corrimos el orquestador DOS VECES en el mismo día, la tabla vigente tiene
--     EXACTAMENTE 2 FILAS (1 de 'HEALTHY_QUERY_OK' y 1 de 'REPAIRED_QUERY_RUN2'), sin
--     ningún registro duplicado.
SELECT id_server, ip_server, port, query_tag, detail_text, captured_at, date_insert
FROM psql.lab_incident_recovery
ORDER BY captured_at;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query')
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query')
);

-- 3. Eliminar consultas y definiciones de tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name IN ('lab_pg_healthy_query', 'lab_pg_broken_query');

DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE target_schema = 'psql' AND target_table = 'lab_incident_recovery'
);

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_incident_recovery';

-- 4. Eliminar política de particionamiento en prttb y tablas físicas creadas
DELETE FROM prttb.ctl_partition_policy
WHERE target_schema = 'psql' AND target_table = 'his_lab_incident_recovery';

DROP TABLE IF EXISTS psql.his_lab_incident_recovery CASCADE;
DROP TABLE IF EXISTS psql.lab_incident_recovery CASCADE;

-- 5. Eliminar servidor ficticio sin alcance y credencial de prueba
DELETE FROM fdw.cat_servers
WHERE ip_server = '198.51.100.250'::INET AND port = 5432;

DELETE FROM fdw.cat_logins
WHERE auth_user = 'lab_unreachable_user';

COMMIT;
