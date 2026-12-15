/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 05 : Embudo Fail-Fast de Discovery y Escala Masiva (+6,000 Servidores)
   ARCHIVO GITHUB : labs/05_lab_discovery_funnel_and_massive_scale.sql
   ORQUESTADOR    : fdw.sp_orchestrate_discovery (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE)
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   Antes de recolectar métricas de negocio, el framework necesita saber qué servidores están
   vivos, qué versión exacta de motor tienen y qué bases de datos están en línea (ONLINE).
   Si intentaras conectarte directamente por SQL a 6,000 servidores sin filtrar primero,
   los servidores apagados o bloqueados por firewall congelarían los hilos esperando timeouts.

   Para resolverlo, fdw.sp_orchestrate_discovery ejecuta un EMBUDO FAIL-FAST DE 3 FASES:
   • FASE 1 — TCP_CHECK (Sonda de Red Ultra-Rápida):
       Verifica a nivel de socket TCP si la IP y el puerto responden en ~1-2 segundos.
       Si el puerto está cerrado o la IP no responde, marca el servidor como INACTIVO en
       fdw.cat_server_health y ABORTA inmediatamente (nunca intenta SQL_DISCOVERY ni DB_PROBE).
   • FASE 2 — SQL_DISCOVERY (Inventario de Instancia):
       Solo para servidores que pasaron TCP_CHECK. Abre una sola conexión a default_db,
       extrae la versión exacta del motor (fdw.cat_versions) y lista todas las bases de datos
       con su estado ONLINE/OFFLINE (fdw.cat_databases). Si falla la contraseña o permisos,
       marca error en cat_server_health y ABORTA antes de llegar a DB_PROBE.
   • FASE 3 — DB_PROBE (Certificación Individual de Bases de Datos):
       Solo para servidores que pasaron SQL_DISCOVERY. Abre una conexión ligera a cada base
       de datos con status = 1 (ONLINE) para certificar en fdw.cat_db_health que realmente
       acepta conexiones (detectando bases corruptas, en recuperación o restringidas).

   2. MODOS DE OPERACIÓN Y COMPORTAMIENTOS SEGÚN PARÁMETROS (ON-PREMISE vs CLOUD / +6,000)
   -----------------------------------------------------------------------------------------
   El comportamiento del embudo se adapta dinámicamente mediante dos interruptores globales
   en fdw.config (o mediante los parámetros explícitos de sp_orchestrate_discovery):

   • COMPORTAMIENTO A — Modo On-Premise Estándar (TCP_CHECK = TRUE, DB_PROBE = TRUE):
       Ejecuta las 3 fases completas. Garantiza certificación al 100% tanto del servidor como
       de cada base de datos individual antes de despachar consultas de recolección.

   • COMPORTAMIENTO B — Modo Escala Masiva +6,000 Servidores (TCP_CHECK = TRUE, DB_PROBE = FALSE):
       Cuando administras +6,000 servidores con decenas de miles de bases de datos, sondear
       una por una en Fase 3 multiplica las conexiones. Al apagar discovery_enable_db_probe:
       - El embudo ejecuta TCP_CHECK (Fase 1) y SQL_DISCOVERY (Fase 2).
       - Omite por completo la Fase 3 (DB_PROBE), ahorrando miles de handshakes.
       - Durante la recolección posterior (sp_orchestrate_remote_tasks), aunque uses
         p_require_healthy => TRUE, el motor exige que el servidor esté sano en
         cat_server_health pero acepta directamente todas las BDs con status = 1 en
         cat_databases sin exigir filas del día en cat_db_health.

   • COMPORTAMIENTO C — Modo Cloud PaaS / RDS / Cloud SQL (TCP_CHECK = FALSE):
       En servicios gestionados en la nube donde COPY ... FROM PROGRAM está bloqueado por
       seguridad del proveedor, se apaga discovery_enable_tcp_check = false. El embudo omite
       la Fase 1 de sockets y salta directamente a Fase 2 (SQL_DISCOVERY).

   • COMPORTAMIENTO D — Sin Discovery Previo (lvl_exec = 'SERVER' vs 'DATABASE'):
       - Consultas de nivel SERVER (lvl_exec = 'SERVER'): NO requieren Discovery previo ni
         dependen de cat_databases ni cat_db_health; toman default_db y server_version
         directamente de fdw.cat_servers.
       - Consultas de nivel DATABASE (lvl_exec = 'DATABASE'): NO se ejecutan si nunca se ha
         corrido Discovery para ese servidor (devuelve 0 tareas), porque incluso con
         p_require_healthy => FALSE el motor necesita el inventario de fdw.cat_databases.

   3. ¿QUÉ VAS A LOGRAR AL COMPLETARLO?
   -----------------------------------------------------------------------------------------
   - Pondrás a competir 3 perfiles de servidor en una misma corrida de Discovery:
     1) Un servidor con IP inalcanzable ('198.51.100.201') -> Morirá en Fase 1 (TCP_CHECK).
     2) Un servidor con puerto abierto pero contraseña errónea -> Pasará Fase 1 y morirá en
        Fase 2 (SQL_DISCOVERY) sin generar tareas de DB_PROBE.
     3) Tu servidor sano real -> Completará las 3 fases (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE).
   - Luego apagarás discovery_enable_db_probe = false para comprobar en vivo cómo el embudo
     opera en Modo Escala Masiva (+6,000 servidores) omitiendo la Fase 3 y permitiendo que
     fn_get_scheduled_queries siga resolviendo tareas con p_require_healthy => TRUE.
   - Limpiarás todos los registros de prueba al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 2 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de tu servidor : Reemplaza '192.0.2.10' y 5432 por un servidor PostgreSQL
                                   real y sano ya registrado en tu tabla fdw.cat_servers.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (SERVIDORES DE PRUEBA Y CREDENCIAL INVÁLIDA)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Crear una credencial con contraseña deliberadamente INCORRECTA para probar Fase 2
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_logins (auth_user, auth_password, description, is_active)
SELECT
    'lab_bad_auth_user',
    pgp_sym_encrypt('ContrasenaIncorrecta_123!', current_setting('fdw.vault_key')),
    'Credencial inválida Laboratorio 05 (Prueba de corte Fail-Fast en Fase 2 SQL_DISCOVERY)',
    TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM fdw.cat_logins WHERE auth_user = 'lab_bad_auth_user'
);

-- -----------------------------------------------------------------------------------------
-- PASO 2A: Registrar Servidor 1 — IP Inalcanzable / Puerto Cerrado (Prueba Fase 1 TCP_CHECK)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_servers (
    id_dbms, id_credential, ip_server, port, default_db, environment, is_active
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_credential FROM fdw.cat_logins WHERE auth_user = 'lab_bad_auth_user' LIMIT 1),
    '198.51.100.201'::INET,
    5432,
    'postgres',
    'DEV',
    TRUE
)
ON CONFLICT (ip_server, port) DO UPDATE
SET is_active = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 2B: Registrar Servidor 2 — Puerto Abierto (apunta a tu IP real) pero puerto/credencial
--          o instancia con fallo de autenticación (Prueba corte en Fase 2 SQL_DISCOVERY)
-- * Usamos tu misma IP real en un puerto distinto o simulamos con credencial inválida en
--   otro puerto si tienes dos instancias; si solo tienes una instancia, este bloque registra
--   la IP real en puerto 5439 (puerto cerrado) o puedes apuntarlo a una segunda instancia real.
-- [REEMPLAZAR] Cambia '192.0.2.10' por la IP de tu servidor PostgreSQL real.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_servers (
    id_dbms, id_credential, ip_server, port, default_db, environment, is_active
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_credential FROM fdw.cat_logins WHERE auth_user = 'lab_bad_auth_user' LIMIT 1),
    '192.0.2.10'::INET,   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL real
    5439,                 -- Puerto no escuchando (fallará rápido en TCP_CHECK)
    'postgres',
    'DEV',
    TRUE
)
ON CONFLICT (ip_server, port) DO UPDATE
SET is_active = TRUE;

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN DEL LABORATORIO Y VALIDACIÓN DE LOS 3 COMPORTAMIENTOS
-- =========================================================================================

-- -----------------------------------------------------------------------------------------
-- PRUEBA 1: MODO ON-PREMISE COMPLETO (TCP_CHECK = TRUE, DB_PROBE = TRUE)
-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor SANO real.
-- Observa en los mensajes NOTICE cómo:
-- • 198.51.100.201:5432 y 192.0.2.10:5439 mueren en Fase 1 (TCP_CHECK) en ~1 segundo.
-- • Tu servidor sano avanza a Fase 2 (SQL_DISCOVERY) y luego a Fase 3 (DB_PROBE).
-- -----------------------------------------------------------------------------------------
CALL fdw.sp_orchestrate_discovery(
    p_server_ids => ARRAY(
        SELECT id_server FROM fdw.cat_servers
        WHERE (ip_server = '198.51.100.201'::INET AND port = 5432)
           OR (ip_server = '192.0.2.10'::INET     AND port = 5439)
           OR (ip_server = '192.0.2.10'::INET     AND port = 5432) -- <--- [REEMPLAZAR] IP y Puerto sano real
    ),
    p_max_workers   => 4,
    p_run_tcp_check => TRUE,
    p_run_db_probe  => TRUE,
    p_verbose       => TRUE
);

-- VALIDACIÓN 1A: Verificar el Embudo Fail-Fast en fdw.job_tasks del último Discovery
-- Verás claramente qué fases se crearon por cada servidor (los caídos solo tienen TCP_CHECK).
SELECT task_id, job_id, phase, ip_server, port, target_db_name, task_status, duration_sec, error_log
FROM fdw.vw_job_tasks
WHERE job_id = (SELECT MAX(job_id) FROM fdw.jobs WHERE job_type = 'DISCOVERY')
ORDER BY ip_server, port, task_id;

-- VALIDACIÓN 1B: Verificar el tablero de salud de servidores (fdw.vw_server_health_latest)
SELECT ip_server, port, dbms_name, is_alive, tcp_latency_ms, sql_latency_ms,
       active_dbs_count, error_stage, error_message
FROM fdw.vw_server_health_latest
WHERE ip_server IN ('198.51.100.201'::INET, '192.0.2.10'::INET)
ORDER BY ip_server, port;

-- VALIDACIÓN 1C: Verificar el tablero de salud por base de datos (fdw.vw_db_health_latest)
-- [REEMPLAZAR] Cambia '192.0.2.10' por la IP de tu servidor sano real.
SELECT ip_server, port, db_name, is_accessible, connect_latency_ms, checked_at
FROM fdw.vw_db_health_latest
WHERE ip_server = '192.0.2.10'::INET
ORDER BY db_name;


-- -----------------------------------------------------------------------------------------
-- PRUEBA 2: MODO ESCALA MASIVA (+6,000 SERVIDORES / CLOUD) -> Apagando DB_PROBE
-- Cambiamos discovery_enable_db_probe = 'false' en fdw.config y volvemos a correr Discovery
-- sobre tu servidor sano. Verás que:
-- 1) Se ejecutan TCP_CHECK y SQL_DISCOVERY, pero se OMITE por completo DB_PROBE.
-- 2) Al consultar fn_get_scheduled_queries con p_require_healthy => TRUE, el motor sigue
--    aprobando todas las BDs con status = 1 sin exigir filas nuevas en cat_db_health.
-- -----------------------------------------------------------------------------------------
UPDATE fdw.config
SET config_value = 'false'
WHERE config_key = 'discovery_enable_db_probe';

-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor sano real.
CALL fdw.sp_orchestrate_discovery(
    p_server_ids => ARRAY(
        SELECT id_server FROM fdw.cat_servers
        WHERE ip_server = '192.0.2.10'::INET AND port = 5432 -- <--- [REEMPLAZAR]
    ),
    p_max_workers => 4,
    p_verbose     => TRUE
);

-- Comprobar que en el último job de Discovery NO existe ninguna tarea con phase = 'DB_PROBE'
SELECT phase, COUNT(*) AS total_tareas, MIN(task_status) AS estado
FROM fdw.job_tasks
WHERE job_id = (SELECT MAX(job_id) FROM fdw.jobs WHERE job_type = 'DISCOVERY')
GROUP BY phase
ORDER BY phase;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Restaura discovery_enable_db_probe = 'true' y elimina los servidores ficticios creados.
-- =========================================================================================
BEGIN;

-- 1. Restaurar el parámetro global discovery_enable_db_probe a su valor por defecto ('true')
UPDATE fdw.config
SET config_value = 'true'
WHERE config_key = 'discovery_enable_db_probe';

-- 2. Eliminar historial de salud de los servidores ficticios del laboratorio
-- [REEMPLAZAR] Ajusta '192.0.2.10' si cambiaste la IP del puerto 5439 en Paso 2B.
DELETE FROM fdw.cat_server_health
WHERE (ip_server = '198.51.100.201'::INET AND port = 5432)
   OR (ip_server = '192.0.2.10'::INET     AND port = 5439);

-- 3. Eliminar los servidores ficticios y la credencial de prueba
DELETE FROM fdw.cat_servers
WHERE (ip_server = '198.51.100.201'::INET AND port = 5432)
   OR (ip_server = '192.0.2.10'::INET     AND port = 5439);

DELETE FROM fdw.cat_logins
WHERE auth_user = 'lab_bad_auth_user';

COMMIT;
