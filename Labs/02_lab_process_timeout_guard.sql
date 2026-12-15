/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 02 : Guardián de Timeouts a Nivel de Proceso S.O. (process_timeout_sec)
   ARCHIVO GITHUB : labs/02_lab_process_timeout_guard.sql
   MOTOR          : PostgreSQL (Aplica de forma idéntica a workers de SQL Server)
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   En entornos reales, una consulta remota puede quedarse colgada indefinidamente por un
   bloqueo extremo en el origen, una caída silenciosa de firewall o una sesión zombi de red.
   Si el proceso trabajador (pg_background) no tiene un límite duro a nivel de Sistema
   Operativo, esa ranura de ejecución quedaría secuestrada durante horas.

   Este laboratorio demuestra cómo funciona el guardián process_timeout_sec:
   • process_timeout_sec : Define el tiempo máximo en segundos que el orquestador permite
                           vivir al proceso hijo pg_background antes de intervenir.
                           (0 = ilimitado | NULL = hereda default_process_timeout_sec).
   • Intervención S.O.   : Si el worker excede ese tiempo, el orquestador envía primero
                           pg_cancel_backend() y, si no responde en 300 ms, ejecuta
                           pg_terminate_backend() + pg_background_detach() para liberar
                           el hilo de inmediato y continuar con las demás tareas de la cola.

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
   - Registrarás 2 consultas en un servidor PostgreSQL bajo el ciclo 'ON_DEMAND':
     1) Una consulta "rebelde" que duerme 25 segundos (pg_sleep(25)) pero tiene un límite
        estricto de process_timeout_sec = 5 segundos.
     2) Una consulta rápida normal que responde en milisegundos (process_timeout_sec = 30).
   - Comprobarás que exactamente a los ~5 segundos el orquestador aniquila el proceso colgado
     marcándolo como 'TIMED_OUT' en fdw.job_tasks, mientras la consulta rápida termina en
     'SUCCESS' y el job completo cierra sin quedarse bloqueado.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 2 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de PostgreSQL  : Reemplaza '192.0.2.10' y 5432 por un servidor PG activo
                                   registrado en tu tabla fdw.cat_servers.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (METADATOS, REGLAS Y TABLAS FÍSICAS)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar la tabla destino en el catálogo maestro (fdw.cat_target_tables)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'psql',
    'lab_timeout_test',
    FALSE,
    FALSE,
    'Laboratorio 02: Tabla de pruebas para el guardián de timeouts a nivel de proceso S.O.'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 2: Definir las columnas exactas de retorno (fdw.cat_target_columns)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'test_case',   'VARCHAR(50)'),
    (2, 'status_note', 'VARCHAR(150)'),
    (3, 'checked_at',  'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'lab_timeout_test'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3A: Registrar la consulta COLGADA (Simula bloqueo de 25s con límite de 5s)
-- • process_timeout_sec = 5 -> El orquestador matará el proceso exactamente a los 5 segundos.
-- • statement_timeout_ms = 60000 -> Evita que el servidor remoto la cancele antes que el
--   guardián local del S.O., garantizando que sea el orquestador quien dispare TIMED_OUT.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, statement_timeout_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_timeout_test'),
    'lab_pg_hung_query',
    $pgsql$
    SELECT
        'HUNG_QUERY_25S'::VARCHAR(50) AS test_case,
        ('Nunca deberia insertarse porque muere a los 5s: ' || pg_sleep(25)::TEXT)::VARCHAR(150) AS status_note,
        clock_timestamp() AS checked_at
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    0,
    60000,    -- Timeout remoto de 60s (superior al guardián local)
    5,        -- [CLAVE] Timeout guardián del proceso OS pg_background = 5 segundos
    '10.0',
    '999',
    'Laboratorio 02: Simula una consulta colgada por 25s que debe ser terminada a los 5s'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query                = EXCLUDED.query,
    id_target_table      = EXCLUDED.id_target_table,
    statement_timeout_ms = EXCLUDED.statement_timeout_ms,
    process_timeout_sec  = EXCLUDED.process_timeout_sec,
    is_active            = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 3B: Registrar la consulta RÁPIDA DE CONTROL (Completa en milisegundos)
-- Demuestra que el fallo por timeout de una consulta NO detiene ni afecta al resto del job.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, statement_timeout_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_timeout_test'),
    'lab_pg_fast_control_query',
    $pgsql$
    SELECT
        'FAST_CONTROL_OK'::VARCHAR(50) AS test_case,
        'Ejecucion exitosa en paralelo sin verse afectada por el timeout vecino'::VARCHAR(150) AS status_note,
        clock_timestamp() AS checked_at
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    0,
    10000,
    30,       -- Límite cómodo de 30 segundos
    '10.0',
    '999',
    'Laboratorio 02: Consulta sana de control ejecutada en el mismo job'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query                = EXCLUDED.query,
    id_target_table      = EXCLUDED.id_target_table,
    statement_timeout_ms = EXCLUDED.statement_timeout_ms,
    process_timeout_sec  = EXCLUDED.process_timeout_sec,
    is_active            = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Asignar reglas de agenda bajo 'ON_DEMAND' (fdw.cat_query_schedules)
-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor PostgreSQL.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 02 Timeout Guard'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.10'::INET   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL
 AND srv.port      = 5432                 -- <--- [REEMPLAZAR] Puerto de tu servidor PostgreSQL
WHERE q.query_name IN ('lab_pg_hung_query', 'lab_pg_fast_control_query')
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Crear físicamente la tabla destino en PostgreSQL
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'lab_timeout_test',
    p_verbose       => TRUE
);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN DEL LABORATORIO Y VALIDACIÓN DE RESULTADOS
-- =========================================================================================

-- 1. Verificar que el resolutor de agenda detecta ambas tareas con sus respectivos timeouts
SELECT id_server, ip_server, port, query_name, target_db_name,
       schedule_code, priority, process_timeout_sec
FROM fdw.fn_get_scheduled_queries(
    p_run_date        => CURRENT_DATE,
    p_schedule_code   => 'ON_DEMAND',
    p_require_healthy => FALSE
)
WHERE query_name IN ('lab_pg_hung_query', 'lab_pg_fast_control_query');

-- 2. Ejecutar el orquestador (Observa en los mensajes WARNING cómo a los ~5 segundos
--    el guardián termina el worker colgado mientras el worker rápido finaliza en milisegundos)
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => FALSE,
    p_verbose               => TRUE
);

-- 3. VALIDACIÓN A: Estado de las tareas en fdw.vw_job_tasks
--    Comprobarás que:
--    • lab_pg_hung_query         -> task_status = 'TIMED_OUT' y duration_sec ≈ 5.0 - 5.5 seg
--    • lab_pg_fast_control_query -> task_status = 'SUCCESS'   y duration_sec < 1.0 seg
SELECT task_id, job_id, ip_server, port, query_name, process_timeout_sec,
       task_status, duration_sec, error_log
FROM fdw.vw_job_tasks
WHERE query_name IN ('lab_pg_hung_query', 'lab_pg_fast_control_query')
ORDER BY task_id DESC;

-- 4. VALIDACIÓN B: Estado general del Job en fdw.jobs
--    El job completo debe cerrar en estado 'COMPLETED_WITH_ERRORS' (1 exitosa, 1 fallida por timeout)
--    en ~5-6 segundos totales (sin esperar los 25 segundos de la consulta colgada).
SELECT job_id, job_type, status, total_tasks, tasks_succeeded, tasks_failed,
       round(EXTRACT(EPOCH FROM (ended_at - started_at))::NUMERIC, 2) AS total_job_sec
FROM fdw.jobs
WHERE job_id = (
    SELECT MAX(job_id) FROM fdw.job_tasks WHERE query_name = 'lab_pg_hung_query'
);

-- 5. VALIDACIÓN C: Confirmar que la tabla destino solo recibió la fila de la consulta sana
SELECT * FROM psql.lab_timeout_test;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_hung_query', 'lab_pg_fast_control_query')
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_hung_query', 'lab_pg_fast_control_query')
);

-- 3. Eliminar las consultas del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name IN ('lab_pg_hung_query', 'lab_pg_fast_control_query');

-- 4. Eliminar las definiciones de columnas y tabla destino del catálogo
DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE target_schema = 'psql' AND target_table = 'lab_timeout_test'
);

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_timeout_test';

-- 5. Eliminar la tabla física de prueba
DROP TABLE IF EXISTS psql.lab_timeout_test CASCADE;

COMMIT;
