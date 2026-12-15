/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 10 : Tablero de Diagnóstico Forense y Reintento Quirúrgico de Tareas Fallidas
   ARCHIVO GITHUB : labs/10_lab_error_diagnosis_and_targeted_rerun.sql
   COMPONENTES    : fdw.vw_job_tasks + fdw.vw_log_exec_query + fdw.sp_orchestrate_remote_tasks
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   En la operación diaria de cientos o miles de servidores, cuando termina una ventana de
   recolección nocturna es normal que el 99% de las tareas terminen en 'SUCCESS' y un 1%
   falle por un objeto inexistente en un servidor nuevo, un permiso faltante o un micro-corte
   de red. Re-ejecutar desde cero los 500 servidores que ya terminaron bien sería un
   desperdicio enorme de tiempo, red y CPU.

   Este laboratorio demuestra el flujo profesional de Diagnóstico y Recuperación Quirúrgica:
   • Caja Negra Forense (fdw.vw_job_tasks y fdw.vw_log_exec_query):
       Cada fallo remoto queda registrado con precisión quirúrgica (servidor, base de datos,
       consulta, duración, código/mensaje exacto de error del motor remoto y SQL ejecutado
       con contraseñas completamente enmascaradas por seguridad).
   • Reintento Quirúrgico Dirigido (p_server_ids y p_query_names):
       Una vez corregida la causa raíz (permiso, tabla o SQL), sp_orchestrate_remote_tasks
       permite relanzar ÚNICAMENTE los servidores o consultas específicos que fallaron,
       completando la fotografía vigente (keep_latest_snapshot = TRUE) sin repetir ni
       duplicar el trabajo de los servidores que ya habían finalizado con éxito.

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
   - Registrarás 2 consultas bajo 'ON_DEMAND':
     1) lab_pg_healthy_audit : Consulta válida que se ejecutará con éxito en la Corrida 1.
     2) lab_pg_broken_audit  : Consulta con un error SQL deliberado (tabla inexistente) que
        fallará en la Corrida 1.
   - Ejecutarás la Corrida 1 y diagnosticarás el fallo exacto en fdw.vw_job_tasks y
     fdw.vw_log_exec_query (comprobando además que las credenciales salen enmascaradas).
   - Repararás el SQL de lab_pg_broken_audit y lanzarás una Corrida 2 QUIRÚRGICA filtrando
     p_query_names => ARRAY['lab_pg_broken_audit'] para comprobar que:
     * lab_pg_healthy_audit NO se vuelve a ejecutar (se respeta su trabajo previo).
     * lab_pg_broken_audit se ejecuta, pasa a 'SUCCESS' y consolida sus filas en la tabla
       vigente junto con los datos de la primera consulta.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 2 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de PostgreSQL  : Reemplaza '192.0.2.10' y 5432 por tu servidor PG activo
                                   registrado en tu tabla fdw.cat_servers.
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (CONSULTA SANA + CONSULTA CON FALLO CONTROLADO)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar tabla destino dual (Histórica particionada + Fotografía Vigente)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'psql',
    'lab_forensic_rerun',
    TRUE,
    TRUE,
    'Laboratorio 10: Tabla de pruebas para diagnóstico forense y reintento quirúrgico'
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
    (1, 'source_task', 'VARCHAR(60)'),
    (2, 'metric_info', 'VARCHAR(150)'),
    (3, 'recorded_at', 'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql'
  AND t.target_table  = 'lab_forensic_rerun'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3A: Registrar consulta SANA (Terminará en SUCCESS desde la Corrida 1)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_forensic_rerun'),
    'lab_pg_healthy_audit',
    $pgsql$
    SELECT
        'HEALTHY_TASK_RUN1'::VARCHAR(60) AS source_task,
        ('Base actual: ' || current_database())::VARCHAR(150) AS metric_info,
        clock_timestamp() AS recorded_at
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '10.0',
    '999',
    'Laboratorio 10: Consulta sana que completa bien en la primera corrida'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 3B: Registrar consulta CON FALLO DELIBERADO (Apunta a una tabla inexistente)
-- Fallará en la Corrida 1 para que podamos diagnosticarla y relanzar solo esta consulta.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_forensic_rerun'),
    'lab_pg_broken_audit',
    $pgsql$
    SELECT
        'BROKEN_TASK_INITIAL'::VARCHAR(60) AS source_task,
        columna_inexistente::VARCHAR(150)  AS metric_info,
        clock_timestamp()                  AS recorded_at
    FROM esquema_fantasma_lab10.tabla_que_no_existe
    $pgsql$,
    'SERVER', -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    '10.0',
    '999',
    'Laboratorio 10: Consulta con error SQL controlado para prueba de diagnóstico y re-corrida'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Asignar reglas de agenda bajo 'ON_DEMAND' para ambas consultas
-- [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor PostgreSQL.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 10 Diagnóstico y Rerun'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.10'::INET   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL
 AND srv.port      = 5432                 -- <--- [REEMPLAZAR] Puerto de tu servidor PostgreSQL
WHERE q.query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit')
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Aprovisionar tablas físicas (histórica particionada + fotografía vigente)
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'lab_forensic_rerun',
    p_verbose       => TRUE
);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: CORRIDA 1 (FALLO), DIAGNÓSTICO FORENSE, REPARACIÓN Y RE-CORRIDA QUIRÚRGICA
-- =========================================================================================

-- -----------------------------------------------------------------------------------------
-- FASE 1: Ejecutar Corrida Inicial (1 tarea terminará en SUCCESS y 1 en FAILED)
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
-- FASE 2: Tablero de Diagnóstico Forense (Identificar qué falló, dónde y por qué)
-- -----------------------------------------------------------------------------------------

-- 2A. Vista de tareas del último job: Muestra lab_pg_healthy_audit = SUCCESS y
--     lab_pg_broken_audit = FAILED con el error exacto capturado.
SELECT task_id, job_id, ip_server, port, query_name, task_status, duration_sec, error_log
FROM fdw.vw_job_tasks
WHERE query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit')
ORDER BY task_id DESC;

-- 2B. Bitácora técnica detallada (fdw.vw_log_exec_query):
--     Observa el detalle del fallo y comprueba que las contraseñas en query_exec
--     están enmascaradas como '*********' (Zero-Trust).
SELECT id, ip_server, port, query_name, status, rows_affected, duration_sec, error_detail, query_exec
FROM fdw.vw_log_exec_query
WHERE query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit')
ORDER BY id DESC;

-- -----------------------------------------------------------------------------------------
-- FASE 3: Corregir la consulta fallida y ejecutar RE-CORRIDA QUIRÚRGICA
-- -----------------------------------------------------------------------------------------

-- 3A. Reparar el SQL de lab_pg_broken_audit en el catálogo
UPDATE fdw.cat_queries
SET query = $pgsql$
    SELECT
        'RECOVERED_TASK_RERUN'::VARCHAR(60) AS source_task,
        ('Recuperado exitosamente en modo quirurgico: ' || version())::VARCHAR(150) AS metric_info,
        clock_timestamp() AS recorded_at
    $pgsql$
WHERE query_name = 'lab_pg_broken_audit';

-- 3B. Relanzar ÚNICAMENTE la consulta corregida mediante p_query_names
--     (Puedes combinarlo también con p_server_ids => ARRAY[...] si solo falló un servidor).
--     Observa en los mensajes INFO que se despacha 1 sola tarea (lab_pg_broken_audit) y
--     NO se vuelve a ejecutar lab_pg_healthy_audit.
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_query_names           => ARRAY['lab_pg_broken_audit'], -- [CLAVE] Filtro quirúrgico
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- -----------------------------------------------------------------------------------------
-- FASE 4: Validación Final de Recuperación
-- -----------------------------------------------------------------------------------------

-- 4A. Verificar historial de ejecuciones en fdw.vw_log_exec_query:
--     • lab_pg_healthy_audit tiene solo 1 ejecución (SUCCESS de Corrida 1).
--     • lab_pg_broken_audit  tiene 2 ejecuciones (1 FAILED de Corrida 1 + 1 SUCCESS de Corrida 2).
SELECT query_name, status, COUNT(*) AS total_corridas, MAX(end_time) AS ultima_ejecucion
FROM fdw.vw_log_exec_query
WHERE query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit')
GROUP BY query_name, status
ORDER BY query_name, status;

-- 4B. Confirmar que la tabla vigente consolidada tiene los datos completos de AMBAS tareas
SELECT id_server, ip_server, port, source_task, metric_info, recorded_at
FROM psql.lab_forensic_rerun
ORDER BY recorded_at;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit')
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit')
);

-- 3. Eliminar consultas y definiciones de tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name IN ('lab_pg_healthy_audit', 'lab_pg_broken_audit');

DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE target_schema = 'psql' AND target_table = 'lab_forensic_rerun'
);

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'psql' AND target_table = 'lab_forensic_rerun';

-- 4. Eliminar política de particionamiento en prttb y tablas físicas creadas
DELETE FROM prttb.ctl_partition_policy
WHERE target_schema = 'psql' AND target_table = 'his_lab_forensic_rerun';

DROP TABLE IF EXISTS psql.his_lab_forensic_rerun CASCADE;
DROP TABLE IF EXISTS psql.lab_forensic_rerun CASCADE;

COMMIT;
