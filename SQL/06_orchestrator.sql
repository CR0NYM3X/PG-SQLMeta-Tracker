/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   MÓDULO : Orquestadores Multi-Hilo pg_background (Discovery Separado + Recolección Agendada)
   VERSIÓN: V2.0.0 (Fail-Fast Funnel, Process-Level Timeout Guard & Multi-Server Arrays)
========================================================================================= */

BEGIN;

-- =========================================================================================
-- 1. TABLA PADRE DE ORQUESTACIÓN: fdw.jobs
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.jobs (
    job_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_type            VARCHAR(50)  NOT NULL,                    -- Ej: 'DISCOVERY_PIPELINE', 'FULL_AUTO_PIPELINE', 'SCHEDULE_MONTHLY'
    run_date            DATE         NOT NULL DEFAULT CURRENT_DATE,
    schedule_filter     VARCHAR(30)  NULL,                        -- NULL = Todos los ciclos del día | Ej: 'MONTHLY'
    orchestrator_pid    INT          NOT NULL,
    execution_params    JSONB        NOT NULL,
    status              VARCHAR(30)  NOT NULL DEFAULT 'RUNNING'
                        CHECK (status IN ('RUNNING', 'COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN')),
    total_tasks         INT          NOT NULL DEFAULT 0,
    tasks_succeeded     INT          NOT NULL DEFAULT 0,
    tasks_failed        INT          NOT NULL DEFAULT 0,
    started_at          TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    ended_at            TIMESTAMPTZ  NULL
);

CREATE INDEX IF NOT EXISTS idx_fdw_jobs_status
ON fdw.jobs (status, started_at DESC)
WHERE status = 'RUNNING';

CREATE INDEX IF NOT EXISTS idx_fdw_jobs_run_date
ON fdw.jobs (run_date DESC, job_id DESC);

COMMENT ON TABLE fdw.jobs 
IS 'Cabecera maestra de ejecuciones de los orquestadores pg_background (Discovery y Recolección Agendada).';


-- =========================================================================================
-- 2. TABLA HIJA DE TAREAS Y WORKERS: fdw.job_tasks
-- =========================================================================================
CREATE TABLE fdw.job_tasks (
    task_id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id              BIGINT       NOT NULL REFERENCES fdw.jobs(job_id) ON DELETE CASCADE,
    task_phase          VARCHAR(20)  NOT NULL CHECK (task_phase IN ('TCP_CHECK', 'SQL_DISCOVERY', 'DB_PROBE', 'COLLECTION')),
    id_server           INT          NOT NULL,
    ip_server           VARCHAR(255) NOT NULL,
    port                INT          NOT NULL,
    id_query            INT          NULL,                        -- NULL en sondas TCP_CHECK / SQL_DISCOVERY / DB_PROBE
    query_name          VARCHAR(100) NOT NULL,
    target_db_name      VARCHAR(255) NOT NULL,
    schedule_code       VARCHAR(30)  NOT NULL,
    priority            INT          NOT NULL DEFAULT 100,
    process_timeout_sec INT          NOT NULL DEFAULT 1200,       -- 0 = Ilimitado | >0 = Timeout guardián a nivel de proceso OS
    status              VARCHAR(35)  NOT NULL DEFAULT 'PENDING'
                        CHECK (status IN ('PENDING', 'RUNNING', 'SUCCESS', 'FAILED', 'TIMED_OUT', 'SKIPPED_TIME_LIMIT', 'ABORTED_BY_CUTOFF', 'ABORTED_ORPHAN')),
    child_pid           INT          NULL,
    child_cookie        BIGINT       NULL,
    started_at          TIMESTAMPTZ  NULL,
    ended_at            TIMESTAMPTZ  NULL,
    error_log           TEXT         NULL
);

CREATE INDEX idx_fdw_job_tasks_dispatch ON fdw.job_tasks (job_id, task_phase, status, priority, task_id); 
CREATE INDEX idx_fdw_job_tasks_running_worker ON fdw.job_tasks (job_id, status, child_pid) WHERE status = 'RUNNING'; 
CREATE INDEX idx_fdw_job_tasks_server_active ON fdw.job_tasks (job_id, id_server) WHERE status = 'RUNNING';
COMMENT ON TABLE fdw.job_tasks IS 'Cola transaccional y bitácora forense de cada worker pg_background con control de timeout por proceso OS.';



CREATE TABLE IF NOT EXISTS fdw.log_snapshot_consolidation (
    consolidation_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id           BIGINT       NOT NULL REFERENCES fdw.jobs(job_id) ON DELETE CASCADE,
    id_target_table  INT          NOT NULL REFERENCES fdw.cat_target_tables(id_target_table) ON DELETE RESTRICT,
    target_schema    VARCHAR(100) NOT NULL,
    target_table     VARCHAR(100) NOT NULL,
    hist_table       VARCHAR(100) NOT NULL,
    table_seq        INT          NOT NULL DEFAULT 1,
    total_tables     INT          NOT NULL DEFAULT 1,
    current_stage    VARCHAR(35)  NOT NULL DEFAULT 'PENDING'
                     CHECK (current_stage IN (
                         'PENDING',
                         'BUILDING_STAGE_NEW',
                         'BUILDING_STAGE_KEPT',
                         'SWAPPING_TRUNCATE',
                         'ANALYZING',
                         'COMPLETED',
                         'FAILED'
                     )),
    ok_servers_cnt   INT          NOT NULL DEFAULT 0,
    rows_new         BIGINT       NOT NULL DEFAULT 0,
    rows_kept        BIGINT       NOT NULL DEFAULT 0,
    started_at       TIMESTAMPTZ  NULL,
    stage_updated_at TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    ended_at         TIMESTAMPTZ  NULL,
    error_msg        TEXT         NULL,
    UNIQUE (job_id, id_target_table)
);

CREATE INDEX IF NOT EXISTS idx_fdw_log_snapshot_job_lookup ON fdw.log_snapshot_consolidation (job_id, table_seq ASC);
COMMENT ON TABLE fdw.log_snapshot_consolidation IS 'Bitácora granular con seguimiento por etapa en tiempo real (COMMIT intermedio) para la consolidación local de tablas vigentes.';


-- =========================================================================================
-- 3.2 VISTA DE PROGRESO EN VIVO DE CONSOLIDACIÓN DE SNAPSHOTS: fdw.vw_snapshot_progress
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_snapshot_progress AS
WITH job_snap_summary AS (
    SELECT
        l.job_id,
        COUNT(*)                                                                  AS total_tables,
        COUNT(*) FILTER (WHERE l.current_stage = 'COMPLETED')                     AS completed_tables,
        COUNT(*) FILTER (WHERE l.current_stage = 'FAILED')                        AS failed_tables,
        COUNT(*) FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_tables,
        MAX(l.target_schema || '.' || l.target_table)
            FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_table_name,
        MAX(l.current_stage)
            FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_stage,
        MIN(l.started_at)                                                         AS snap_started_at,
        MAX(l.ended_at)                                                           AS snap_ended_at,
        SUM(
            CASE l.current_stage
                WHEN 'PENDING'             THEN 0.00
                WHEN 'BUILDING_STAGE_NEW'  THEN 0.25
                WHEN 'BUILDING_STAGE_KEPT' THEN 0.55
                WHEN 'SWAPPING_TRUNCATE'   THEN 0.80
                WHEN 'ANALYZING'           THEN 0.92
                WHEN 'COMPLETED'           THEN 1.00
                WHEN 'FAILED'              THEN 1.00
                ELSE 0.00
            END
        )                                                                         AS weighted_units
    FROM fdw.log_snapshot_consolidation l
    GROUP BY l.job_id
)
SELECT
    l.consolidation_id,
    l.job_id,
    j.status                                                                      AS job_status,
    l.table_seq || ' / ' || l.total_tables                                        AS tabla_progreso,
    l.target_schema || '.' || l.target_table                                      AS tabla_vigente,
    l.target_schema || '.' || l.hist_table                                        AS tabla_historica,
    l.current_stage                                                               AS etapa_actual,
    CASE l.current_stage
        WHEN 'PENDING'             THEN 0.00
        WHEN 'BUILDING_STAGE_NEW'  THEN 25.00
        WHEN 'BUILDING_STAGE_KEPT' THEN 55.00
        WHEN 'SWAPPING_TRUNCATE'   THEN 80.00
        WHEN 'ANALYZING'           THEN 92.00
        WHEN 'COMPLETED'           THEN 100.00
        WHEN 'FAILED'              THEN 100.00
        ELSE 0.00
    END                                                                           AS tabla_pct,
    ROUND((s.weighted_units / GREATEST(s.total_tables, 1)::NUMERIC) * 100.0, 2)   AS job_snapshot_pct,
    l.ok_servers_cnt                                                              AS servidores_actualizados,
    l.rows_new                                                                    AS filas_nuevas_hoy,
    l.rows_kept                                                                   AS filas_conservadas_previas,
    ROUND(
        EXTRACT(EPOCH FROM (COALESCE(l.ended_at, clock_timestamp()) - COALESCE(l.started_at, l.stage_updated_at)))::NUMERIC,
        2
    )                                                                             AS duracion_tabla_sec,
    CASE
        WHEN s.completed_tables = 0 OR s.snap_started_at IS NULL THEN NULL
        WHEN (s.completed_tables + s.failed_tables) >= s.total_tables THEN 0.0
        ELSE ROUND(
            (
                EXTRACT(EPOCH FROM (clock_timestamp() - s.snap_started_at))::NUMERIC
                / GREATEST(s.completed_tables, 1)::NUMERIC
            ) * (s.total_tables - s.completed_tables - s.failed_tables)::NUMERIC,
            1
        )
    END                                                                           AS est_remaining_sec,
    l.started_at,
    l.stage_updated_at,
    l.ended_at,
    l.error_msg
FROM fdw.log_snapshot_consolidation l
JOIN fdw.jobs j             ON j.job_id = l.job_id
JOIN job_snap_summary s     ON s.job_id = l.job_id
ORDER BY l.job_id DESC, l.table_seq ASC;

COMMENT ON VIEW fdw.vw_snapshot_progress
IS 'Monitoreo en vivo de avance por tabla y porcentaje ponderado por etapa durante fdw.sp_consolidate_current_snapshots.';

-- =========================================================================================
-- 3. VISTA OPERATIVA DE MONITOREO DE WORKERS EN VIVO: fdw.vw_job_tasks
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_job_tasks AS
SELECT t.task_id,
       t.job_id,
       j.run_date,
       j.status                                                                                       AS job_status,
       t.task_phase,
       t.id_server,
       t.ip_server,
       t.port,
       d.name                                                                                         AS dbms_name,
       t.id_query,
       t.query_name,
       q.lvl_exec,
       t.target_db_name,
       t.schedule_code,
       t.priority,
       t.process_timeout_sec,
       t.status                                                                                       AS task_status,
       t.child_pid,
       t.child_cookie,
       round(EXTRACT(EPOCH FROM (COALESCE(t.ended_at, clock_timestamp()) - t.started_at))::NUMERIC, 3) AS duration_sec,
       t.started_at,
       t.ended_at,
       t.error_log
FROM fdw.job_tasks t
JOIN fdw.jobs j             ON j.job_id   = t.job_id
LEFT JOIN fdw.cat_queries q ON q.id_query = t.id_query
LEFT JOIN fdw.cat_dbms d    ON d.id_dbms  = q.id_dbms;

 

CREATE OR REPLACE VIEW fdw.vw_jobs_progress AS
WITH target_universe AS (
    SELECT
        j.job_id,
        COUNT(s.id_server) AS expected_servers
    FROM fdw.jobs j
    LEFT JOIN fdw.cat_servers s
      ON j.job_type = 'DISCOVERY_PIPELINE'
     AND s.is_active = TRUE
     AND EXISTS (
         SELECT 1 FROM fdw.cat_dbms d
         WHERE d.id_dbms = s.id_dbms AND d.is_supported = TRUE AND d.is_driver_installed = TRUE
     )
     AND (
         COALESCE(j.execution_params -> 'server_ids', j.execution_params -> 'server_ids_filter') IS NULL
         OR jsonb_typeof(COALESCE(j.execution_params -> 'server_ids', j.execution_params -> 'server_ids_filter')) = 'null'
         OR s.id_server = ANY (
             ARRAY(
                 SELECT jsonb_array_elements_text(
                     COALESCE(j.execution_params -> 'server_ids', j.execution_params -> 'server_ids_filter')
                 )::INT
             )
         )
     )
     AND (
         NULLIF(COALESCE(j.execution_params ->> 'environment', j.execution_params ->> 'environment_filter'), '') IS NULL
         OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(
             COALESCE(j.execution_params ->> 'environment', j.execution_params ->> 'environment_filter')
         ))
     )
    GROUP BY j.job_id
),
task_metrics AS (
    SELECT
        t.job_id,
        COALESCE(
            MAX(t.task_phase) FILTER (WHERE t.status IN ('RUNNING', 'PENDING')),
            MAX(t.task_phase)
        ) AS current_phase,
        COUNT(*)                                                                  AS enqueued_tasks,
        COUNT(*) FILTER (WHERE t.status = 'RUNNING')                              AS running_workers,
        COUNT(*) FILTER (WHERE t.status = 'PENDING')                              AS pending_tasks,
        COUNT(*) FILTER (WHERE t.status = 'SUCCESS')                              AS ok_tasks,
        COUNT(*) FILTER (WHERE t.status IN ('FAILED', 'TIMED_OUT', 'ABORTED_ORPHAN', 'ABORTED_BY_CUTOFF', 'SKIPPED_TIME_LIMIT')) AS failed_tasks,
        COUNT(*) FILTER (WHERE t.task_phase = 'TCP_CHECK'     AND t.status NOT IN ('PENDING', 'RUNNING')) AS tcp_done,
        COUNT(*) FILTER (WHERE t.task_phase = 'TCP_CHECK'     AND t.status = 'SUCCESS')                    AS tcp_ok,
        COUNT(*) FILTER (WHERE t.task_phase = 'SQL_DISCOVERY' AND t.status NOT IN ('PENDING', 'RUNNING')) AS sql_done,
        COUNT(*) FILTER (WHERE t.task_phase = 'SQL_DISCOVERY' AND t.status = 'SUCCESS')                    AS sql_ok,
        COUNT(*) FILTER (WHERE t.task_phase = 'DB_PROBE')                                                  AS db_enqueued,
        COUNT(*) FILTER (WHERE t.task_phase = 'DB_PROBE'      AND t.status NOT IN ('PENDING', 'RUNNING')) AS db_done
    FROM fdw.job_tasks t
    GROUP BY t.job_id
),
snapshot_metrics AS (
    SELECT
        l.job_id,
        COUNT(*)                                                                  AS snap_total_tables,
        COUNT(*) FILTER (WHERE l.current_stage IN ('COMPLETED', 'FAILED'))        AS snap_done_tables,
        MAX(l.target_schema || '.' || l.target_table || ' (' || l.current_stage || ')')
            FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_snap_detail,
        SUM(
            CASE l.current_stage
                WHEN 'PENDING'             THEN 0.00
                WHEN 'BUILDING_STAGE_NEW'  THEN 0.25
                WHEN 'BUILDING_STAGE_KEPT' THEN 0.55
                WHEN 'SWAPPING_TRUNCATE'   THEN 0.80
                WHEN 'ANALYZING'           THEN 0.92
                WHEN 'COMPLETED'           THEN 1.00
                WHEN 'FAILED'              THEN 1.00
                ELSE 0.00
            END
        )                                                                         AS snap_weighted_units
    FROM fdw.log_snapshot_consolidation l
    GROUP BY l.job_id
)
SELECT
    j.job_id,
    j.job_type,
    j.status,
    CASE
        WHEN j.status = 'RUNNING'
             AND j.job_type <> 'DISCOVERY_PIPELINE'
             AND COALESCE(tm.running_workers, 0) = 0
             AND COALESCE(tm.pending_tasks, 0) = 0
             AND COALESCE(tm.ok_tasks, 0) > 0
             AND COALESCE((j.execution_params ->> 'consolidate_snapshots')::BOOLEAN, TRUE) = TRUE
            THEN COALESCE('SNAPSHOT_CONSOLIDATION: ' || sm.active_snap_detail, 'SNAPSHOT_CONSOLIDATION')
        ELSE COALESCE(tm.current_phase, 'INITIALIZING')
    END AS current_phase,
    CASE
        WHEN j.status IN ('COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN')
            THEN 100.00
        WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN
            ROUND(
                CASE
                    WHEN GREATEST(COALESCE(tu.expected_servers, 0), COALESCE(tm.enqueued_tasks, 0), 1) = 0 THEN 0.00
                    WHEN COALESCE((j.execution_params ->> 'run_tcp_check')::BOOLEAN, TRUE) = FALSE THEN
                        (
                            (LEAST(COALESCE(tm.sql_done, 0)::NUMERIC / GREATEST(COALESCE(tu.expected_servers, 1), 1), 1.0) * 40.0)
                            +
                            (
                                CASE
                                    WHEN COALESCE(tm.sql_done, 0) < GREATEST(COALESCE(tu.expected_servers, 1), 1) THEN 0.0
                                    WHEN COALESCE(tm.sql_ok, 0) = 0 THEN 60.0
                                    WHEN COALESCE(tm.db_enqueued, 0) = 0 THEN 0.0
                                    ELSE (COALESCE(tm.db_done, 0)::NUMERIC / tm.db_enqueued::NUMERIC) * 60.0
                                END
                            )
                        )
                    ELSE
                        (
                            (LEAST(COALESCE(tm.tcp_done, 0)::NUMERIC / GREATEST(COALESCE(tu.expected_servers, 1), 1), 1.0) * 20.0)
                            +
                            (
                                CASE
                                    WHEN COALESCE(tm.tcp_done, 0) < GREATEST(COALESCE(tu.expected_servers, 1), 1) THEN 0.0
                                    WHEN COALESCE(tm.tcp_ok, 0) = 0 THEN 30.0
                                    ELSE LEAST(COALESCE(tm.sql_done, 0)::NUMERIC / tm.tcp_ok::NUMERIC, 1.0) * 30.0
                                END
                            )
                            +
                            (
                                CASE
                                    WHEN COALESCE(tm.tcp_done, 0) < GREATEST(COALESCE(tu.expected_servers, 1), 1) THEN 0.0
                                    WHEN COALESCE(tm.tcp_ok, 0) > 0 AND COALESCE(tm.sql_done, 0) < tm.tcp_ok THEN 0.0
                                    WHEN COALESCE(tm.sql_ok, 0) = 0 THEN 50.0
                                    WHEN COALESCE(tm.db_enqueued, 0) = 0 THEN 0.0
                                    ELSE (COALESCE(tm.db_done, 0)::NUMERIC / tm.db_enqueued::NUMERIC) * 50.0
                                END
                            )
                        )
                END,
                2
            )
        ELSE
            ROUND(
                CASE
                    WHEN COALESCE(tm.enqueued_tasks, 0) = 0 THEN 0.00
                    ELSE ((COALESCE(tm.ok_tasks, 0) + COALESCE(tm.failed_tasks, 0))::NUMERIC / tm.enqueued_tasks::NUMERIC) * 100.0
                END,
                2
            )
    END AS collection_pct,
    CASE
        WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN NULL
        WHEN COALESCE((j.execution_params ->> 'consolidate_snapshots')::BOOLEAN, TRUE) = FALSE THEN NULL
        WHEN COALESCE(sm.snap_total_tables, 0) = 0 THEN
            CASE WHEN j.status IN ('COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN') THEN 100.00 ELSE NULL END
        WHEN j.status IN ('COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN') THEN 100.00
        ELSE ROUND((COALESCE(sm.snap_weighted_units, 0)::NUMERIC / sm.snap_total_tables::NUMERIC) * 100.0, 2)
    END AS snapshot_pct,
    CASE WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN tu.expected_servers ELSE tm.enqueued_tasks END AS target_scope,
    COALESCE(tm.enqueued_tasks, 0)  AS enqueued_tasks,
    COALESCE(tm.running_workers, 0) AS running_workers,
    COALESCE(tm.pending_tasks, 0)   AS pending_tasks,
    COALESCE(tm.ok_tasks, 0)        AS ok_tasks,
    COALESCE(tm.failed_tasks, 0)    AS failed_tasks,
    ROUND(EXTRACT(EPOCH FROM (COALESCE(j.ended_at, clock_timestamp()) - j.started_at))::NUMERIC, 2) AS elapsed_sec,
    CASE
        WHEN j.status <> 'RUNNING' OR (COALESCE(tm.ok_tasks, 0) + COALESCE(tm.failed_tasks, 0)) = 0 THEN NULL
        WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN NULL
        WHEN COALESCE(tm.pending_tasks, 0) = 0 AND COALESCE(tm.running_workers, 0) = 0 THEN NULL
        ELSE ROUND(
            (
                EXTRACT(EPOCH FROM (clock_timestamp() - j.started_at))::NUMERIC
                / (COALESCE(tm.ok_tasks, 0) + COALESCE(tm.failed_tasks, 0))::NUMERIC
            ) * COALESCE(tm.pending_tasks, 0)::NUMERIC,
            1
        )
    END AS est_remaining_sec,
    j.execution_params,
    j.started_at,
    j.ended_at
FROM fdw.jobs j
LEFT JOIN target_universe tu  ON tu.job_id = j.job_id
LEFT JOIN task_metrics tm     ON tm.job_id = j.job_id
LEFT JOIN snapshot_metrics sm ON sm.job_id = j.job_id;


-- =========================================================================================
-- VISTA OPERATIVA DE HILOS pg_background ACTIVOS EN VIVO: fdw.vw_active_workers
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_active_workers AS
SELECT
    a.pid                                                                                    AS worker_pid,
    t.job_id,
    t.task_id,
    t.task_phase                                                                             AS fase,
    d.name                                                                                   AS motor,
    t.ip_server || ':' || t.port                                                             AS servidor_remoto,
    COALESCE(s.custom_params ->> 'hostname', '-')                                            AS hostname,
    t.target_db_name                                                                         AS bd_destino,
    t.query_name                                                                             AS consulta,
    a.state                                                                                  AS estado_pg,
    COALESCE(a.wait_event_type || ':' || a.wait_event, 'CPU_ACTIVE')                         AS evento_espera,
    round(EXTRACT(EPOCH FROM (clock_timestamp() - a.query_start))::NUMERIC, 2)               AS segs_ejecucion,
    t.process_timeout_sec                                                                    AS timeout_max_sec,
    GREATEST(
        t.process_timeout_sec - round(EXTRACT(EPOCH FROM (clock_timestamp() - a.query_start))::NUMERIC, 0),
        0
    )                                                                                        AS segs_restantes_timeout,
    left(regexp_replace(COALESCE(a.query, ''), '\s+', ' ', 'g'), 110)                        AS sentencia_worker
FROM pg_catalog.pg_stat_activity a
LEFT JOIN fdw.job_tasks t   ON t.child_pid = a.pid AND t.status = 'RUNNING'
LEFT JOIN fdw.cat_servers s ON s.id_server = t.id_server
LEFT JOIN fdw.cat_dbms d    ON d.id_dbms   = s.id_dbms
WHERE a.backend_type = 'pg_background'
ORDER BY segs_ejecucion DESC NULLS LAST, a.pid ASC;

COMMENT ON VIEW fdw.vw_active_workers
IS 'Monitoreo en tiempo real de procesos bgworker pg_background activos cruzados con fdw.job_tasks y tiempos restantes de timeout.';

REVOKE ALL ON TABLE fdw.vw_active_workers FROM PUBLIC;

 
/* =========================================================================================
   NOMBRE      : fdw.sp_worker_tcp_probe
   ¿QUÉ HACE?  : Trabajador individual (worker) que prueba si un servidor específico (IP o
                 DNS) tiene su puerto de red abierto (TCP) y guarda el resultado en
                 fdw.cat_server_health.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta el resultado (tcp_ok = 1 o 0
                 y latencia) en fdw.cat_server_health.
   FUNCIONAMIENTO:
                 Busca ip_server (IP o DNS) y puerto en fdw.cat_servers como texto directo,
                 ejecuta fdw.pg_tcpcheck con el tiempo límite indicado y registra si hubo
                 respuesta TCP.
   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor a probar en fdw.cat_servers.
   - p_timeout (INT | Default: 2):
       Tiempo máximo de espera en segundos para la prueba TCP.
   - p_task_id (BIGINT | Default: NULL):
       ID de la tarea en fdw.job_tasks que lanzó este worker.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_worker_tcp_probe(
    IN p_id_server INT,
    IN p_timeout   INT    DEFAULT 2,
    IN p_task_id   BIGINT DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv       RECORD;
    v_res       RECORD;
BEGIN
    -- 1. Aislar search_path del worker
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    -- 2. Obtener host (IP o DNS) y puerto del servidor desde cat_servers
    SELECT s.id_server, s.ip_server, s.ip_server AS ip_text, s.port, upper(d.name) AS dbms_name
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    -- 3. Ejecutar sonda TCP a nivel de S.O. mediante fdw.pg_tcpcheck
    SELECT status_connect, latency_ms
    INTO v_res
    FROM fdw.pg_tcpcheck(format('%s:%s', v_srv.ip_text, v_srv.port), v_srv.port, p_timeout, 'error')
    LIMIT 1;

    -- 4. Registrar resultado y latencia en fdw.cat_server_health
    INSERT INTO fdw.cat_server_health (
        task_id, id_server, ip_server, port, dbms_name,
        tcp_ok, sql_ok, tcp_latency_ms, sql_latency_ms, error_msg
    ) VALUES (
        p_task_id, v_srv.id_server, v_srv.ip_server, v_srv.port, v_srv.dbms_name,
        CASE WHEN COALESCE(v_res.status_connect, FALSE) THEN 1 ELSE 0 END,
        0,
        v_res.latency_ms,
        NULL,
        CASE WHEN COALESCE(v_res.status_connect, FALSE) THEN NULL
             ELSE format('TCP timeout/refused hacia %s:%s (%ss)', v_srv.ip_text, v_srv.port, p_timeout)
        END
    );
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_tcp_probe(INT, INT, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_worker_tcp_probe(INT, INT, BIGINT) IS
'¿QUÉ HACE?: Worker que prueba el alcance de red TCP de un servidor (IP o DNS) y registra su estado en fdw.cat_server_health.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado); inserta el resultado TCP en fdw.cat_server_health.
FUNCIONAMIENTO: Obtiene ip_server:puerto de cat_servers como texto directo, ejecuta fdw.pg_tcpcheck y guarda tcp_ok (1/0) y latencia.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_timeout (INT, default 2): Segundos máximos de espera para la prueba TCP.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks.';


/* =========================================================================================
   NOMBRE      : fdw.sp_worker_sql_discovery
   ¿QUÉ HACE?  : Trabajador individual (worker) que valida el acceso SQL a un servidor remoto,
                 descubre su versión exacta y extrae la lista de todas sus bases de datos activas.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); guarda la versión en fdw.cat_versions,
                 las bases de datos en fdw.cat_databases y actualiza sql_ok = 1 o 0 en
                 fdw.cat_server_health.
   FUNCIONAMIENTO:
                 Ejecuta secuencialmente las consultas 'cat_versions' y 'cat_databases' mediante
                 sp_execute_remote_query y actualiza el registro de salud del servidor en el job.

   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor a descubrir en fdw.cat_servers.

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra de bóveda. Si es NULL, hereda la variable de sesión SET fdw.vault_key.

   - p_task_id (BIGINT | Default: NULL):
       ID de la tarea en fdw.job_tasks que lanzó este worker.
========================================================================================= */

CREATE OR REPLACE PROCEDURE fdw.sp_worker_sql_discovery(
    IN p_id_server INT,
    IN p_vault_key TEXT   DEFAULT NULL,
    IN p_task_id   BIGINT DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv           RECORD;
    v_qry_ver_id    INT;
    v_qry_dbs_id    INT;
    v_t0            TIMESTAMPTZ := clock_timestamp();
    v_ver_ok        BOOLEAN := FALSE;
    v_dbs_ok        BOOLEAN := FALSE;
    v_err_msg       TEXT;
    v_latency_ms    NUMERIC(10,2);
    v_health_id     BIGINT;
    v_curr_job_id   BIGINT;
    v_detected_ver  VARCHAR(50);
BEGIN
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    SELECT s.id_server, s.ip_server, s.port, upper(d.name) AS dbms_name, s.id_dbms
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT id_query INTO v_qry_ver_id
    FROM fdw.cat_queries
    WHERE id_dbms = v_srv.id_dbms AND query_name = 'cat_versions' AND is_active = TRUE
    LIMIT 1;

    SELECT id_query INTO v_qry_dbs_id
    FROM fdw.cat_queries
    WHERE id_dbms = v_srv.id_dbms AND query_name = 'cat_databases' AND is_active = TRUE
    LIMIT 1;

    -- Paso 1: Ejecutar cat_versions (valida credenciales, permisos y extrae versión)
    IF v_qry_ver_id IS NOT NULL THEN
        CALL fdw.sp_execute_remote_query(v_srv.id_server, v_qry_ver_id, NULL, p_vault_key, FALSE, p_task_id);

        SELECT (status = 'OK'), error_msg
        INTO v_ver_ok, v_err_msg
        FROM fdw.log_exec_query
        WHERE task_id = p_task_id AND id_query = v_qry_ver_id
        ORDER BY id DESC LIMIT 1;

        -- Sincronizar versión descubierta hacia fdw.cat_servers.server_version
        IF COALESCE(v_ver_ok, FALSE) THEN
            SELECT NULLIF(substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)'), '')
            INTO v_detected_ver
            FROM fdw.cat_versions v
            WHERE v.ip_server = v_srv.ip_server
              AND v.port      = v_srv.port
            ORDER BY v.date_insert DESC
            LIMIT 1;

            IF v_detected_ver IS NOT NULL THEN
                UPDATE fdw.cat_servers
                SET server_version = v_detected_ver
                WHERE id_server = v_srv.id_server
                  AND server_version IS DISTINCT FROM v_detected_ver;
            END IF;
        END IF;
    ELSE
        v_err_msg := 'Query cat_versions no configurada en fdw.cat_queries.';
    END IF;

    -- Paso 2: Si cat_versions pasó, extraer cat_databases inmediatamente en el mismo worker
    IF COALESCE(v_ver_ok, FALSE) THEN
        IF v_qry_dbs_id IS NOT NULL THEN
            CALL fdw.sp_execute_remote_query(v_srv.id_server, v_qry_dbs_id, NULL, p_vault_key, FALSE, p_task_id);

            SELECT (status = 'OK'), error_msg
            INTO v_dbs_ok, v_err_msg
            FROM fdw.log_exec_query
            WHERE task_id = p_task_id AND id_query = v_qry_dbs_id
            ORDER BY id DESC LIMIT 1;
        ELSE
            v_err_msg := 'Query cat_databases no configurada en fdw.cat_queries.';
        END IF;
    END IF;

    v_latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

    -- Localizar si existió registro de TCP_CHECK dentro del mismo job_id
    SELECT job_id INTO v_curr_job_id
    FROM fdw.job_tasks
    WHERE task_id = p_task_id;

    SELECT sh.id INTO v_health_id
    FROM fdw.cat_server_health sh
    JOIN fdw.job_tasks jt ON jt.task_id = sh.task_id
    WHERE jt.job_id    = v_curr_job_id
      AND sh.id_server = v_srv.id_server
    ORDER BY sh.id DESC
    LIMIT 1
    FOR UPDATE OF sh;

    IF v_health_id IS NOT NULL THEN
        UPDATE fdw.cat_server_health
        SET task_id        = p_task_id,
            sql_ok         = CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN 1 ELSE 0 END,
            sql_latency_ms = v_latency_ms,
            error_msg      = CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN NULL ELSE COALESCE(v_err_msg, 'Fallo en SQL Discovery') END,
            date_insert    = clock_timestamp()
        WHERE id = v_health_id;
    ELSE
        -- Modo Cloud / Sin TCP_CHECK: registra la salud directa (tcp_ok = 1 si respondió SQL, tcp_latency_ms = NULL)
        INSERT INTO fdw.cat_server_health (
            task_id, id_server, ip_server, port, dbms_name,
            tcp_ok, sql_ok, tcp_latency_ms, sql_latency_ms, error_msg
        ) VALUES (
            p_task_id,
            v_srv.id_server,
            v_srv.ip_server,
            v_srv.port,
            v_srv.dbms_name,
            CASE WHEN COALESCE(v_ver_ok, FALSE) THEN 1 ELSE 0 END,
            CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN 1 ELSE 0 END,
            NULL,
            v_latency_ms,
            CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN NULL ELSE COALESCE(v_err_msg, 'Fallo en SQL Discovery (Modo sin TCP_CHECK)') END
        );
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_sql_discovery(INT, TEXT, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_worker_sql_discovery(INT, TEXT, BIGINT) IS
'¿QUÉ HACE?: Worker que valida credenciales SQL, descubre la versión del motor y extrae las bases de datos de un servidor.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); llena cat_versions, cat_databases y actualiza sql_ok en fdw.cat_server_health.
FUNCIONAMIENTO: Ejecuta las queries cat_versions y cat_databases vía sp_execute_remote_query y registra la salud SQL del servidor.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL hereda SET fdw.vault_key.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks.';



/* =========================================================================================
   NOMBRE      : fdw.sp_worker_db_probe
   ¿QUÉ HACE?  : Trabajador individual (worker) que valida la accesibilidad de una base de
                 datos específica delegando la prueba de conectividad al driver estándar
                 del motor: fdw.sp_driver_<dbms_code>_probe(JSONB).
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta el resultado (is_reachable = 1
                 o 0, latencia y mensaje de error si falló) en fdw.cat_db_health.
   FUNCIONAMIENTO:
                 Obtiene ip_server (IP o DNS) como texto directo, descifra la contraseña en
                 RAM, valida en pg_catalog.pg_proc que exista el procedimiento driver
                 fdw.sp_driver_<dbms_code>_probe(JSONB), empaqueta el contexto en JSONB,
                 ejecuta la sonda mediante fdw.sp_dispatch_driver_probe y registra el estado
                 en fdw.cat_db_health.
   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor en fdw.cat_servers.
   - p_db_name (VARCHAR | Obligatorio):
       Nombre de la base de datos específica que se va a probar.
   - p_timeout (INT | Default: 2):
       Tiempo máximo en segundos permitido para conectar y responder la sonda de conectividad.
   - p_vault_key (TEXT | Default: NULL):
       Llave maestra de bóveda. Si es NULL, hereda SET fdw.vault_key.
   - p_task_id (BIGINT | Default: NULL):
       ID de la tarea en fdw.job_tasks que lanzó este worker.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_worker_db_probe(
    IN p_id_server INT,
    IN p_db_name   VARCHAR,
    IN p_timeout   INT     DEFAULT 2,
    IN p_vault_key TEXT    DEFAULT NULL,
    IN p_task_id   BIGINT  DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv            RECORD;
    v_vault_key      TEXT;
    v_plain_password TEXT;
    v_app_name       TEXT;
    v_sslmode        TEXT;
    v_tds_version    TEXT;
    v_user_mapping   TEXT;
    v_proc_name      TEXT;
    v_ctx            JSONB;
    v_t0             TIMESTAMPTZ := clock_timestamp();
    v_ok             SMALLINT := 0;
    v_err_msg        TEXT := NULL;
    v_latency_ms     NUMERIC(10,2);
BEGIN
    -- 1. Configurar entorno de ejecución silencioso para el worker de sonda
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('client_min_messages', 'warning', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    -- 2. Obtener metadatos del servidor (ip_server directo para IP/DNS), código del motor y credencial cifrada
    SELECT s.id_server, s.ip_server, s.ip_server AS ip_text, s.port,
           upper(d.name) AS dbms_name,
           lower(trim(d.dbms_code)) AS dbms_code_lower,
           COALESCE(s.custom_params, '{}'::jsonb) AS custom_params,
           l.auth_user, l.auth_password
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
    JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    -- 3. Descifrar contraseña en RAM y cargar parámetros globales
    v_vault_key      := COALESCE(NULLIF(p_vault_key, ''), NULLIF(current_setting('fdw.vault_key', true), ''));
    v_plain_password := fdw.pgp_sym_decrypt(v_srv.auth_password, v_vault_key);

    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'application_name'), 'SQLMeta Tracker') INTO v_app_name;
    SELECT COALESCE(v_srv.custom_params ->> 'sslmode', (SELECT value FROM fdw.config WHERE name = 'default_sslmode'), 'prefer') INTO v_sslmode;
    SELECT COALESCE(v_srv.custom_params ->> 'tds_version', (SELECT value FROM fdw.config WHERE name = 'tds_version'), '7.4') INTO v_tds_version;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'user_mapping_tds_fdw'), 'postgres') INTO v_user_mapping;

    -- 4. Validar contrato del probe driver y ejecutar sonda vía despachador estático
    BEGIN
        IF v_srv.dbms_code_lower !~ '^[a-z0-9_]+$' THEN
            RAISE EXCEPTION 'Código de motor inválido (%).', v_srv.dbms_code_lower;
        END IF;

        v_proc_name := 'sp_driver_' || v_srv.dbms_code_lower || '_probe';

        IF NOT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_proc p
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'fdw'
              AND p.proname = v_proc_name
              AND p.prokind = 'p'
        ) THEN
            RAISE EXCEPTION 'Contrato de driver incompleto: no existe fdw.%(JSONB).', v_proc_name;
        END IF;

        v_ctx := jsonb_build_object(
            'id_server',      v_srv.id_server,
            'ip_text',        v_srv.ip_text,
            'port',           v_srv.port,
            'db_name',        p_db_name,
            'timeout',        p_timeout,
            'custom_params',  v_srv.custom_params,
            'auth_user',      v_srv.auth_user,
            'plain_password', v_plain_password,
            'app_name',       v_app_name,
            'sslmode',        v_sslmode,
            'tds_version',    v_tds_version,
            'user_mapping',   v_user_mapping
        );

        CALL fdw.sp_dispatch_driver_probe(v_srv.dbms_code_lower, v_ctx);

        v_ok := 1;
    EXCEPTION WHEN OTHERS THEN
        v_ok      := 0;
        v_err_msg := SQLERRM;
    END;

    -- 5. Calcular latencia y registrar resultado en fdw.cat_db_health
    v_latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

    INSERT INTO fdw.cat_db_health (
        task_id, id_server, ip_server, port, db_name, is_reachable, latency_ms, error_msg
    ) VALUES (
        p_task_id, v_srv.id_server, v_srv.ip_server, v_srv.port, p_db_name, v_ok, v_latency_ms, v_err_msg
    );
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_db_probe(INT, VARCHAR, INT, TEXT, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_worker_db_probe(INT, VARCHAR, INT, TEXT, BIGINT) IS
'¿QUÉ HACE?: Worker que delega la prueba de conectividad individual (SELECT 1) al driver estándar fdw.sp_driver_<dbms_code>_probe(JSONB).
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Registra is_reachable (1/0) y latencia en fdw.cat_db_health.
FUNCIONAMIENTO: Obtiene ip_server (IP o DNS) como texto directo, descifra la credencial en RAM, valida el contrato del driver en pg_proc, empaqueta el contexto en JSONB e invoca fdw.sp_dispatch_driver_probe.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_db_name (VARCHAR, obligatorio): Nombre de la base de datos a probar.
- p_timeout (INT, default 2): Tiempo límite en segundos para la prueba.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL hereda SET fdw.vault_key.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks.';


/* =========================================================================================
   NOMBRE      : fdw.sp_orchestrate_discovery
   ¿QUÉ HACE?  : Orquestador paralelo (multi-hilo con pg_background) que ejecuta la fase de
                 Descubrimiento y Certificación de Salud sobre todos los servidores (o un grupo
                 filtrado) antes de lanzar la recolección masiva.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Crea el registro del Job en fdw.jobs,
                 encola y ejecuta tareas en fdw.job_tasks, actualiza cat_server_health, cat_versions,
                 cat_databases y cat_db_health, e imprime el avance en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Opera como un embudo en 3 etapas (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE): si un
                 servidor falla en TCP no pasa a SQL, y si falla en SQL no pasa a DB_PROBE. Controla
                 timeouts por proceso OS, límites de hilos por servidor y horas límite (cutoff).
   PARÁMETROS  :
   - p_server_ids (INT[] | Default: NULL):
       Filtra qué servidores descubrir. NULL = Todos los servidores activos | ARRAY[1,5,...].
   - p_environment (VARCHAR | Default: NULL):
       Filtra por ambiente (ej. 'PROD', 'QA', 'LAB'). NULL = Todos los ambientes.
   - p_max_workers (INT | Default: NULL):
       Máximo de procesos paralelos simultáneos (pg_background). NULL = Hasta 15 (tope config).
   - p_force_rescan (BOOLEAN | Default: FALSE):
       FALSE = Omite servidores certificados hoy | TRUE = Fuerza el re-escaneo completo.
   - p_run_tcp_check (BOOLEAN | Default: NULL):
       NULL = Lee discovery_enable_tcp_check | TRUE = Sonda TCP | FALSE = Omite TCP (Cloud/PaaS).
   - p_run_db_probe (BOOLEAN | Default: NULL):
       NULL = Lee discovery_enable_db_probe | TRUE = SELECT 1 por cada BD | FALSE = Omite DB_PROBE.
   - p_cutoff_time (TIME | Default: NULL):
       Hora límite del día para detener el despacho de nuevas tareas pendientes.
   - p_kill_active_on_cutoff (BOOLEAN | Default: FALSE):
       FALSE = Deja terminar workers activos | TRUE = Cancela/termina workers activos al cutoff.
   - p_vault_key (TEXT | Default: NULL):
       Llave maestra para descifrar credenciales. NULL lee SET fdw.vault_key.
   - p_verbose (BOOLEAN | Default: FALSE):
       TRUE = Muestra progreso detallado en consola | FALSE = Ejecución silenciosa.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_orchestrate_discovery(
    IN p_server_ids             INT[]   DEFAULT NULL,         -- NULL = Todos los servidores activos | Ej: ARRAY[1, 5, 12]
    IN p_environment            VARCHAR DEFAULT NULL,         -- NULL = Todos los ambientes | Ej: 'PROD'
    IN p_max_workers            INT     DEFAULT NULL,         -- NULL = Default/cap en fdw.config
    IN p_force_rescan           BOOLEAN DEFAULT FALSE,        -- FALSE = Omite servidores ya certificados hoy | TRUE = Re-escanea todo
    IN p_run_tcp_check          BOOLEAN DEFAULT NULL,         -- NULL = Lee discovery_enable_tcp_check de fdw.config | FALSE = Modo Cloud/PaaS (sin S.O.)
    IN p_run_db_probe           BOOLEAN DEFAULT NULL,         -- NULL = Lee discovery_enable_db_probe de fdw.config | FALSE = Omite SELECT 1 por cada BD
    IN p_cutoff_time            TIME    DEFAULT NULL,
    IN p_kill_active_on_cutoff  BOOLEAN DEFAULT FALSE,
    IN p_vault_key              TEXT    DEFAULT NULL,
    IN p_verbose                BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_job_id                BIGINT;
    v_start_time            TIMESTAMPTZ := clock_timestamp();
    v_execution_params      JSONB;

    v_ext_version           TEXT;
    v_ext_schema            TEXT;
    v_is_v2                 BOOLEAN := FALSE;

    v_global_max_workers    INT;
    v_def_srv_workers       INT;
    v_hard_cap_srv_workers  INT;
    v_eff_max_workers       INT;
    v_max_worker_processes  INT;

    v_cfg_tcp_check         BOOLEAN;
    v_eff_run_tcp_check     BOOLEAN;
    v_cfg_db_probe          BOOLEAN;
    v_eff_run_db_probe      BOOLEAN;
    v_tcp_timeout_sec       INT;
    v_sql_timeout_sec       INT;
    v_db_timeout_sec        INT;
    v_vault_key             TEXT;
    r_cred                  RECORD;

    v_phase                 TEXT;
    v_phases_to_run         TEXT[];
    v_phase_tasks           INT := 0;
    v_total_tasks           INT := 0;
    v_success_count         INT := 0;
    v_failed_count          INT := 0;
    v_active_workers        INT := 0;
    v_pending_tasks         INT := 0;

    r_finished              RECORD;
    r_timed_out             RECORD;
    v_task_id               BIGINT;
    v_srv_id                INT;
    v_ip_text               TEXT;
    v_port                  INT;
    v_target_db             TEXT;
    v_worker_sql            TEXT;
    v_child_pid             INT;
    v_child_cookie          BIGINT;
    v_probe_ok              BOOLEAN;
    v_probe_err             TEXT;
BEGIN
    -- 1. Configurar entorno y validar pre-requisitos (pg_background, concurrencia y bóveda)
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    SELECT e.extversion, n.nspname
    INTO v_ext_version, v_ext_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_background';

    IF v_ext_version IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [INFRAESTRUCTURA]: La extensión "pg_background" no está instalada.';
    END IF;

    IF pg_catalog.split_part(v_ext_version, '.', 1)::INT >= 2 THEN
        v_is_v2 := TRUE;
    END IF;

    SELECT COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'global_max_workers'), 80),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_workers_per_server'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'hard_cap_workers_per_server'), 15),
           COALESCE((SELECT value::BOOLEAN FROM fdw.config WHERE name = 'discovery_enable_tcp_check'), TRUE),
           COALESCE((SELECT value::BOOLEAN FROM fdw.config WHERE name = 'discovery_enable_db_probe'), TRUE),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_tcp_timeout_sec'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_sql_timeout_sec'), 3),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_db_timeout_sec'), 2),
           pg_catalog.current_setting('max_worker_processes')::INT
    INTO v_global_max_workers, v_def_srv_workers, v_hard_cap_srv_workers,
         v_cfg_tcp_check, v_cfg_db_probe, v_tcp_timeout_sec, v_sql_timeout_sec, v_db_timeout_sec, v_max_worker_processes;

    v_eff_run_tcp_check := COALESCE(p_run_tcp_check, v_cfg_tcp_check, TRUE);
    v_eff_run_db_probe  := COALESCE(p_run_db_probe, v_cfg_db_probe, TRUE);
    v_eff_max_workers   := COALESCE(p_max_workers, LEAST(15, v_global_max_workers));

    IF v_eff_max_workers < 1 OR v_eff_max_workers > v_global_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [CONCURRENCIA]: Workers solicitados (%) fuera del rango [1 - %].', v_eff_max_workers, v_global_max_workers;
    END IF;

    IF v_max_worker_processes <= v_eff_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [KERNEL]: max_worker_processes (%) debe ser mayor a p_max_workers (%).', v_max_worker_processes, v_eff_max_workers;
    END IF;

    v_vault_key := COALESCE(NULLIF(p_vault_key, ''), NULLIF(pg_catalog.current_setting('fdw.vault_key', true), ''));
    IF v_vault_key IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [SEGURIDAD]: Llave de bóveda no proporcionada (p_vault_key o SET fdw.vault_key).';
    END IF;

    -- Validar solo las credenciales únicas utilizadas por los servidores activos en el alcance de esta ejecución
    FOR r_cred IN
        SELECT DISTINCT l.id_credential, l.auth_user, l.auth_password, l.is_active
        FROM fdw.cat_servers s
        JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
        JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
        WHERE s.is_active    = TRUE
          AND d.is_supported = TRUE
          AND d.is_driver_installed = TRUE
          AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
          AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
    LOOP
        IF NOT r_cred.is_active THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La credencial id_credential=% (%) asignada a servidores en alcance está inactiva.',
                r_cred.id_credential, r_cred.auth_user;
        END IF;

        BEGIN
            PERFORM fdw.pgp_sym_decrypt(r_cred.auth_password, v_vault_key);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La llave proporcionada no pudo descifrar id_credential=% (%): %',
                r_cred.id_credential, r_cred.auth_user, SQLERRM;
        END;
    END LOOP;

    -- Propagar llave en GUC de sesión padre para que pg_background la herede en sentencia única CALL
    PERFORM pg_catalog.set_config('fdw.vault_key', v_vault_key, false);

    -- Definir pipeline dinámico según modo On-Premise/Cloud (TCP) y alcance de sondas BD (DB_PROBE)
    IF v_eff_run_tcp_check AND v_eff_run_db_probe THEN
        v_phases_to_run := ARRAY['TCP_CHECK', 'SQL_DISCOVERY', 'DB_PROBE'];
    ELSIF v_eff_run_tcp_check AND NOT v_eff_run_db_probe THEN
        v_phases_to_run := ARRAY['TCP_CHECK', 'SQL_DISCOVERY'];
    ELSIF NOT v_eff_run_tcp_check AND v_eff_run_db_probe THEN
        v_phases_to_run := ARRAY['SQL_DISCOVERY', 'DB_PROBE'];
    ELSE
        v_phases_to_run := ARRAY['SQL_DISCOVERY'];
    END IF;

    -- 2. Registrar cabecera Job Discovery en fdw.jobs
    v_execution_params := pg_catalog.jsonb_build_object(
        'server_ids',          p_server_ids,
        'environment',         p_environment,
        'max_workers',         v_eff_max_workers,
        'force_rescan',        p_force_rescan,
        'run_tcp_check',       v_eff_run_tcp_check,
        'run_db_probe',        v_eff_run_db_probe,
        'tcp_timeout_sec',     v_tcp_timeout_sec,
        'sql_timeout_sec',     v_sql_timeout_sec,
        'db_timeout_sec',      v_db_timeout_sec
    );

    INSERT INTO fdw.jobs (
        job_type, run_date, schedule_filter, orchestrator_pid, execution_params, status
    ) VALUES (
        'DISCOVERY_PIPELINE', CURRENT_DATE, 'DISCOVERY', pg_catalog.pg_backend_pid(), v_execution_params, 'RUNNING'
    )
    RETURNING job_id INTO v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[DBA SQUAD - DISCOVERY] Job #% iniciado | TCP_CHECK: % | DB_PROBE: % | Timeouts: TCP=%s, SQL=%s, DB=%s',
            v_job_id,
            CASE WHEN v_eff_run_tcp_check THEN 'ACTIVO' ELSE 'OMITIDO' END,
            CASE WHEN v_eff_run_db_probe  THEN 'ACTIVO' ELSE 'OMITIDO' END,
            v_tcp_timeout_sec, v_sql_timeout_sec, v_db_timeout_sec;
        RAISE INFO '=========================================================================';
    END IF;

    -- 3. Embudo Fail-Fast dinámico por fase (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE)
    FOREACH v_phase IN ARRAY v_phases_to_run LOOP

        IF v_phase = 'TCP_CHECK' THEN
            INSERT INTO fdw.job_tasks (
                job_id, task_phase, id_server, ip_server, port,
                id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
            )
            SELECT v_job_id, 'TCP_CHECK', s.id_server, s.ip_server, s.port,
                   NULL, 'tcp_port_check', COALESCE(NULLIF(trim(s.default_db), ''), 'default'),
                   'DISCOVERY', 1, v_tcp_timeout_sec + 1, 'PENDING'
            FROM fdw.cat_servers s
            JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
            WHERE s.is_active    = TRUE
              AND d.is_supported = TRUE
              AND d.is_driver_installed = TRUE
              AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
              AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
              AND (
                  p_force_rescan
                  OR NOT EXISTS (
                      SELECT 1 FROM fdw.cat_server_health sh
                      WHERE sh.id_server    = s.id_server
                        AND sh.date_insert >= CURRENT_DATE
                        AND sh.tcp_ok = 1 AND sh.sql_ok = 1
                  )
              )
            ORDER BY s.id_server;

        ELSIF v_phase = 'SQL_DISCOVERY' THEN
            IF v_eff_run_tcp_check THEN
                INSERT INTO fdw.job_tasks (
                    job_id, task_phase, id_server, ip_server, port,
                    id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
                )
                SELECT v_job_id, 'SQL_DISCOVERY', t.id_server, t.ip_server, t.port,
                       NULL, 'sql_version_and_dbs', t.target_db_name,
                       'DISCOVERY', 2, (v_sql_timeout_sec * 2) + 2, 'PENDING'
                FROM fdw.job_tasks t
                WHERE t.job_id     = v_job_id
                  AND t.task_phase = 'TCP_CHECK'
                  AND t.status     = 'SUCCESS'
                ORDER BY t.id_server;
            ELSE
                INSERT INTO fdw.job_tasks (
                    job_id, task_phase, id_server, ip_server, port,
                    id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
                )
                SELECT v_job_id, 'SQL_DISCOVERY', s.id_server, s.ip_server, s.port,
                       NULL, 'sql_version_and_dbs', COALESCE(NULLIF(trim(s.default_db), ''), 'default'),
                       'DISCOVERY', 2, (v_sql_timeout_sec * 2) + 2, 'PENDING'
                FROM fdw.cat_servers s
                JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
                WHERE s.is_active    = TRUE
                  AND d.is_supported = TRUE
                  AND d.is_driver_installed = TRUE
                  AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
                  AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
                  AND (
                      p_force_rescan
                      OR NOT EXISTS (
                          SELECT 1 FROM fdw.cat_server_health sh
                          WHERE sh.id_server    = s.id_server
                            AND sh.date_insert >= CURRENT_DATE
                            AND sh.tcp_ok = 1 AND sh.sql_ok = 1
                      )
                  )
                ORDER BY s.id_server;
            END IF;

        ELSIF v_phase = 'DB_PROBE' THEN
            INSERT INTO fdw.job_tasks (
                job_id, task_phase, id_server, ip_server, port,
                id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
            )
            SELECT DISTINCT ON (t.id_server, lower(cdb.db_name))
                   v_job_id, 'DB_PROBE', t.id_server, t.ip_server, t.port,
                   NULL, 'db_select_1_probe', cdb.db_name,
                   'DISCOVERY', 3, v_db_timeout_sec + 1, 'PENDING'
            FROM fdw.job_tasks t
            JOIN fdw.cat_databases cdb
              ON cdb.ip_server   = t.ip_server
             AND cdb.port        = t.port
             AND cdb.date_insert >= CURRENT_DATE
            WHERE t.job_id     = v_job_id
              AND t.task_phase = 'SQL_DISCOVERY'
              AND t.status     = 'SUCCESS'
            ORDER BY t.id_server, lower(cdb.db_name), cdb.date_insert DESC;
        END IF;

        GET DIAGNOSTICS v_phase_tasks = ROW_COUNT;
        v_total_tasks := v_total_tasks + v_phase_tasks;
        UPDATE fdw.jobs SET total_tasks = v_total_tasks WHERE job_id = v_job_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[DISCOVERY - %] Encoladas % tareas...', v_phase, v_phase_tasks;
        END IF;

        LOOP
            -- A. Cosechar workers finalizados (COMMIT agrupado al cierre de la pasada)
            FOR r_finished IN
                SELECT task_id, child_pid, child_cookie, id_server, ip_server, port, target_db_name
                FROM fdw.job_tasks
                WHERE job_id     = v_job_id
                  AND task_phase = v_phase
                  AND status     = 'RUNNING'
                  AND child_pid NOT IN (
                      SELECT pid FROM pg_catalog.pg_stat_activity WHERE backend_type = 'pg_background'
                  )
            LOOP
                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1, $2) AS (result text)', v_ext_schema)
                        USING r_finished.child_pid, r_finished.child_cookie;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1) AS (result text)', v_ext_schema)
                        USING r_finished.child_pid;
                    END IF;

                    IF v_phase = 'TCP_CHECK' THEN
                        SELECT (tcp_ok = 1), error_msg INTO v_probe_ok, v_probe_err
                        FROM fdw.cat_server_health WHERE task_id = r_finished.task_id ORDER BY id DESC LIMIT 1;
                    ELSIF v_phase = 'SQL_DISCOVERY' THEN
                        SELECT (sql_ok = 1), error_msg INTO v_probe_ok, v_probe_err
                        FROM fdw.cat_server_health WHERE task_id = r_finished.task_id ORDER BY id DESC LIMIT 1;
                    ELSE
                        SELECT (is_reachable = 1), error_msg INTO v_probe_ok, v_probe_err
                        FROM fdw.cat_db_health WHERE task_id = r_finished.task_id ORDER BY id DESC LIMIT 1;
                    END IF;

                    IF COALESCE(v_probe_ok, FALSE) THEN
                        UPDATE fdw.job_tasks SET status = 'SUCCESS', ended_at = clock_timestamp() WHERE task_id = r_finished.task_id;
                        v_success_count := v_success_count + 1;
                        IF p_verbose THEN
                            RAISE INFO '    [✓] [%] %:% | BD=% -> OK', v_phase, r_finished.ip_server, r_finished.port, r_finished.target_db_name;
                        END IF;
                    ELSE
                        UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = v_probe_err WHERE task_id = r_finished.task_id;
                        v_failed_count := v_failed_count + 1;
                        IF p_verbose THEN
                            RAISE WARNING '    [X] [%] %:% | BD=% -> %', v_phase, r_finished.ip_server, r_finished.port, r_finished.target_db_name, left(regexp_replace(COALESCE(v_probe_err, 'Probe failed'), '\s+', ' ', 'g'), 130);
                        END IF;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    v_probe_err := SQLERRM;
                    UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = v_probe_err WHERE task_id = r_finished.task_id;
                    v_failed_count := v_failed_count + 1;

                    IF v_phase IN ('TCP_CHECK', 'SQL_DISCOVERY') THEN
                        INSERT INTO fdw.cat_server_health (task_id, id_server, ip_server, port, dbms_name, tcp_ok, sql_ok, error_msg)
                        SELECT r_finished.task_id, s.id_server, s.ip_server, s.port, upper(d.name),
                               CASE WHEN v_phase = 'SQL_DISCOVERY' AND v_eff_run_tcp_check THEN 1 ELSE 0 END, 0,
                               v_probe_err
                        FROM fdw.cat_servers s JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms WHERE s.id_server = r_finished.id_server;
                    ELSE
                        INSERT INTO fdw.cat_db_health (task_id, id_server, ip_server, port, db_name, is_reachable, error_msg)
                        VALUES (r_finished.task_id, r_finished.id_server, r_finished.ip_server, r_finished.port, r_finished.target_db_name, 0, v_probe_err);
                    END IF;

                    IF p_verbose THEN
                        RAISE WARNING '    [X] [%] %:% | BD=% -> WORKER CRASH: %',
                            v_phase, r_finished.ip_server, r_finished.port, r_finished.target_db_name, left(regexp_replace(COALESCE(v_probe_err, 'Worker crash'), '\s+', ' ', 'g'), 130);
                    END IF;

                    BEGIN
                        IF v_is_v2 THEN
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema) USING r_finished.child_pid, r_finished.child_cookie;
                        ELSE
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema) USING r_finished.child_pid;
                        END IF;
                    EXCEPTION WHEN OTHERS THEN NULL; END;
                END;
            END LOOP;
            COMMIT;

            -- B. Timeout Guardián a Nivel de Proceso OS (COMMIT agrupado al cierre de la pasada)
            FOR r_timed_out IN
                SELECT task_id, child_pid, child_cookie, id_server, ip_server, port, target_db_name, process_timeout_sec
                FROM fdw.job_tasks
                WHERE job_id              = v_job_id
                  AND task_phase          = v_phase
                  AND status              = 'RUNNING'
                  AND process_timeout_sec > 0
                  AND EXTRACT(EPOCH FROM (clock_timestamp() - started_at)) >= process_timeout_sec
            LOOP
                BEGIN
                    PERFORM pg_catalog.pg_cancel_backend(r_timed_out.child_pid);
                    PERFORM pg_catalog.pg_sleep(0.2);
                    IF EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE pid = r_timed_out.child_pid) THEN
                        PERFORM pg_catalog.pg_terminate_backend(r_timed_out.child_pid);
                    END IF;
                    BEGIN
                        IF v_is_v2 THEN
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema) USING r_timed_out.child_pid, r_timed_out.child_cookie;
                        ELSE
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema) USING r_timed_out.child_pid;
                        END IF;
                    EXCEPTION WHEN OTHERS THEN NULL; END;
                EXCEPTION WHEN OTHERS THEN NULL; END;

                UPDATE fdw.job_tasks
                SET status    = 'TIMED_OUT',
                    ended_at  = clock_timestamp(),
                    error_log = format('Proceso OS cancelado/terminado por exceder process_timeout_sec (%ss).', r_timed_out.process_timeout_sec)
                WHERE task_id = r_timed_out.task_id;

                IF v_phase IN ('TCP_CHECK', 'SQL_DISCOVERY') THEN
                    INSERT INTO fdw.cat_server_health (task_id, id_server, ip_server, port, dbms_name, tcp_ok, sql_ok, error_msg)
                    SELECT r_timed_out.task_id, s.id_server, s.ip_server, s.port, upper(d.name),
                           CASE WHEN v_phase = 'SQL_DISCOVERY' AND v_eff_run_tcp_check THEN 1 ELSE 0 END, 0,
                           format('Process timeout (%ss) en fase %s', r_timed_out.process_timeout_sec, v_phase)
                    FROM fdw.cat_servers s JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms WHERE s.id_server = r_timed_out.id_server;
                ELSE
                    INSERT INTO fdw.cat_db_health (task_id, id_server, ip_server, port, db_name, is_reachable, error_msg)
                    VALUES (r_timed_out.task_id, r_timed_out.id_server, r_timed_out.ip_server, r_timed_out.port, r_timed_out.target_db_name, 0,
                            format('Process timeout (%ss) en DB_PROBE', r_timed_out.process_timeout_sec));
                END IF;

                v_failed_count := v_failed_count + 1;
                IF p_verbose THEN
                    RAISE WARNING '    [TIMEOUT] [%] %:% | BD=% excedió %s -> Worker terminado.',
                        v_phase, r_timed_out.ip_server, r_timed_out.port, r_timed_out.target_db_name, r_timed_out.process_timeout_sec;
                END IF;
            END LOOP;
            COMMIT;

            SELECT pg_catalog.count(*) INTO v_active_workers FROM fdw.job_tasks WHERE job_id = v_job_id AND task_phase = v_phase AND status = 'RUNNING';
            SELECT pg_catalog.count(*) INTO v_pending_tasks  FROM fdw.job_tasks WHERE job_id = v_job_id AND task_phase = v_phase AND status = 'PENDING';

            EXIT WHEN (v_active_workers = 0 AND v_pending_tasks = 0);

            -- C. Despachador Paralelo (t.ip_server directo para soportar IP y DNS)
            WHILE v_active_workers < v_eff_max_workers AND v_pending_tasks > 0 LOOP
                SELECT t.task_id, t.id_server, t.ip_server, t.port, t.target_db_name
                INTO v_task_id, v_srv_id, v_ip_text, v_port, v_target_db
                FROM fdw.job_tasks t
                JOIN fdw.cat_servers s ON s.id_server = t.id_server
                WHERE t.job_id     = v_job_id
                  AND t.task_phase = v_phase
                  AND t.status     = 'PENDING'
                  AND (
                      SELECT pg_catalog.count(*) FROM fdw.job_tasks r
                      WHERE r.job_id = v_job_id AND r.id_server = t.id_server AND r.status = 'RUNNING'
                  ) < LEAST(
                      GREATEST(COALESCE((s.custom_params ->> 'max_workers')::INT, v_def_srv_workers), 1),
                      v_hard_cap_srv_workers
                  )
                ORDER BY t.priority ASC, t.task_id ASC
                LIMIT 1;

                EXIT WHEN v_task_id IS NULL;

                IF v_phase = 'TCP_CHECK' THEN
                    v_worker_sql := pg_catalog.format('CALL fdw.sp_worker_tcp_probe(%s, %s, %s);', v_srv_id, v_tcp_timeout_sec, v_task_id);
                ELSIF v_phase = 'SQL_DISCOVERY' THEN
                    v_worker_sql := pg_catalog.format('CALL fdw.sp_worker_sql_discovery(%s, NULL, %s);', v_srv_id, v_task_id);
                ELSE
                    v_worker_sql := pg_catalog.format('CALL fdw.sp_worker_db_probe(%s, %L, %s, NULL, %s);', v_srv_id, v_target_db, v_db_timeout_sec, v_task_id);
                END IF;

                UPDATE fdw.job_tasks SET status = 'RUNNING', started_at = clock_timestamp() WHERE task_id = v_task_id;

                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT pid, cookie FROM %I.pg_background_launch($1)', v_ext_schema)
                        INTO v_child_pid, v_child_cookie USING v_worker_sql;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_launch($1)', v_ext_schema)
                        INTO v_child_pid USING v_worker_sql;
                        v_child_cookie := NULL;
                    END IF;

                    UPDATE fdw.job_tasks SET child_pid = v_child_pid, child_cookie = v_child_cookie WHERE task_id = v_task_id;

                    v_active_workers := v_active_workers + 1;
                    v_pending_tasks  := v_pending_tasks - 1;
                EXCEPTION WHEN OTHERS THEN
                    UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = SQLERRM WHERE task_id = v_task_id;
                    v_failed_count  := v_failed_count + 1;
                    v_pending_tasks := v_pending_tasks - 1;
                END;

                v_task_id := NULL;
            END LOOP;
            COMMIT;

            PERFORM pg_catalog.pg_sleep(0.25);
        END LOOP;
    END LOOP;

    -- 4. Limpieza final y cierre del Job Discovery
    IF v_is_v2 THEN
        BEGIN EXECUTE pg_catalog.format('SELECT %I.pg_background_detach_all()', v_ext_schema); EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;

    UPDATE fdw.jobs
    SET total_tasks     = v_total_tasks,
        tasks_succeeded = v_success_count,
        tasks_failed    = v_failed_count,
        ended_at        = clock_timestamp(),
        status          = CASE WHEN v_failed_count > 0 THEN 'COMPLETED_WITH_ERRORS' ELSE 'COMPLETED' END
    WHERE job_id = v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[✓] DISCOVERY FINALIZADO -> Job #% | Total: % | OK: % | Fallidas/Inalcanzables: % | Duración: %',
            v_job_id, v_total_tasks, v_success_count, v_failed_count, (clock_timestamp() - v_start_time);
        RAISE INFO '=========================================================================';
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_orchestrate_discovery(INT[], VARCHAR, INT, BOOLEAN, BOOLEAN, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_orchestrate_discovery(INT[], VARCHAR, INT, BOOLEAN, BOOLEAN, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN) IS
'¿QUÉ HACE?: Orquestador paralelo que descubre versiones y bases de datos y certifica la salud de los servidores (IP o DNS) antes de recolectar.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado); registra el job en fdw.jobs/job_tasks, actualiza tablas de salud/topología e informa avance si p_verbose=TRUE.
FUNCIONAMIENTO: Ejecuta en paralelo un embudo Fail-Fast en 3 fases (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE) con control de timeouts OS y concurrencia.
PARÁMETROS:
- p_server_ids (INT[], default NULL): NULL = Todos los servidores activos | Arreglo INT[] = Solo esos IDs.
- p_environment (VARCHAR, default NULL): NULL = Todos los ambientes | Ej. PROD, QA, LAB.
- p_max_workers (INT, default NULL): Máximo de workers paralelos; NULL usa hasta 15 (tope global_max_workers).
- p_force_rescan (BOOLEAN, default FALSE): FALSE = Omite servidores ya certificados hoy | TRUE = Re-escanea todo.
- p_run_tcp_check (BOOLEAN, default NULL): NULL = Lee discovery_enable_tcp_check | TRUE = Sonda TCP | FALSE = Omite TCP (Cloud/PaaS).
- p_run_db_probe (BOOLEAN, default NULL): NULL = Lee discovery_enable_db_probe | TRUE = SELECT 1 por cada BD | FALSE = Omite DB_PROBE (+6,000 servidores).
- p_cutoff_time (TIME, default NULL): Hora máxima para encolar tareas; NULL = Sin límite.
- p_kill_active_on_cutoff (BOOLEAN, default FALSE): TRUE = Termina workers activos al llegar a p_cutoff_time | FALSE = Solo omite pendientes.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL lee SET fdw.vault_key.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso en consola | FALSE = Silencioso.';



/* =========================================================================================
   NOMBRE      : fdw.sp_orchestrate_remote_tasks
   ¿QUÉ HACE?  : Orquestador principal de recolección masiva. Obtiene las consultas agendadas
                 o filtradas (por servidores p_server_ids y/o consultas p_query_ids), las
                 ejecuta en paralelo usando múltiples procesos pg_background y consolida
                 las fotografías vigentes al finalizar.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Crea el registro del Job en fdw.jobs,
                 administra la cola en fdw.job_tasks, llena las tablas históricas/vigentes y
                 muestra el resumen en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Valida requisitos previos y credenciales de servidores con driver instalado y
                 habilitado, limpia jobs huérfanos (Self-Healing), consulta fdw.fn_get_scheduled_queries,
                 despacha workers respetando límites globales y por servidor, vigila timeouts
                 de proceso OS y, si p_consolidate_snapshots = TRUE, actualiza las tablas vigentes.
   PARÁMETROS  :
   - p_run_date (DATE | Default: CURRENT_DATE): Fecha operativa de agenda.
   - p_schedule_code (VARCHAR | Default: NULL): NULL = Todos los ciclos | Valor = Solo ese ciclo.
   - p_server_ids (INT[] | Default: NULL): NULL = Todos los servidores activos | Arreglo INT[].
   - p_environment (VARCHAR | Default: NULL): NULL = Todos los ambientes | Ej. 'PROD', 'QA', 'LAB'.
   - p_max_workers (INT | Default: NULL): Máximo de workers paralelos; NULL usa hasta 10.
   - p_require_healthy (BOOLEAN | Default: TRUE): TRUE = Exige salud certificada hoy | FALSE = Bypass.
   - p_cutoff_time (TIME | Default: NULL): Hora límite para detener el lanzamiento de pendientes.
   - p_kill_active_on_cutoff (BOOLEAN | Default: FALSE): TRUE = Mata workers activos al cutoff.
   - p_vault_key (TEXT | Default: NULL): Llave maestra de bóveda. NULL lee SET fdw.vault_key.
   - p_keep_history (BOOLEAN | Default: TRUE): TRUE = Conserva detalle en fdw.job_tasks.
   - p_consolidate_snapshots (BOOLEAN | Default: TRUE): TRUE = Consolida snapshots vigentes al cierre.
   - p_verbose (BOOLEAN | Default: FALSE): TRUE = Muestra progreso en consola | FALSE = Silencioso.
   - p_query_ids (INT[] | Default: NULL): NULL = Todas las queries | Arreglo INT[] = Solo esas queries.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_orchestrate_remote_tasks(
    IN p_run_date               DATE    DEFAULT CURRENT_DATE,
    IN p_schedule_code          VARCHAR DEFAULT NULL,
    IN p_server_ids             INT[]   DEFAULT NULL,
    IN p_environment            VARCHAR DEFAULT NULL,
    IN p_max_workers            INT     DEFAULT NULL,
    IN p_require_healthy        BOOLEAN DEFAULT TRUE,
    IN p_cutoff_time            TIME    DEFAULT NULL,
    IN p_kill_active_on_cutoff  BOOLEAN DEFAULT FALSE,
    IN p_vault_key              TEXT    DEFAULT NULL,
    IN p_keep_history           BOOLEAN DEFAULT TRUE,
    IN p_consolidate_snapshots  BOOLEAN DEFAULT TRUE,
    IN p_verbose                BOOLEAN DEFAULT FALSE,
    IN p_query_ids              INT[]   DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_job_id                BIGINT;
    v_start_time            TIMESTAMPTZ := clock_timestamp();
    v_execution_params      JSONB;

    v_ext_version           TEXT;
    v_ext_schema            TEXT;
    v_is_v2                 BOOLEAN := FALSE;

    v_global_max_workers    INT;
    v_def_srv_workers       INT;
    v_hard_cap_srv_workers  INT;
    v_def_proc_timeout_sec  INT;
    v_eff_max_workers       INT;
    v_max_worker_processes  INT;

    v_vault_key             TEXT;
    r_cred                  RECORD;

    v_orphaned_job          RECORD;
    v_healed_count          INT := 0;

    v_total_tasks           INT := 0;
    v_success_count         INT := 0;
    v_failed_count          INT := 0;
    v_active_workers        INT := 0;
    v_pending_tasks         INT := 0;

    r_finished              RECORD;
    r_timed_out             RECORD;
    v_task_id               BIGINT;
    v_srv_id                INT;
    v_ip_text               TEXT;
    v_port                  INT;
    v_qry_id                INT;
    v_qry_name              TEXT;
    v_target_db             TEXT;
    v_worker_sql            TEXT;
    v_child_pid             INT;
    v_child_cookie          BIGINT;
    v_log_has_rows          BOOLEAN;
    v_log_has_err           BOOLEAN;
    v_log_err               TEXT;
BEGIN
    -- 1. Configurar entorno del orquestador y validar extensiones, concurrencia y credenciales
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    SELECT e.extversion, n.nspname
    INTO v_ext_version, v_ext_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_background';

    IF v_ext_version IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [INFRAESTRUCTURA]: La extensión "pg_background" no está instalada en esta base de datos.';
    END IF;

    IF pg_catalog.split_part(v_ext_version, '.', 1)::INT >= 2 THEN
        v_is_v2 := TRUE;
    END IF;

    SELECT COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'global_max_workers'), 80),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_workers_per_server'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'hard_cap_workers_per_server'), 15),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_process_timeout_sec'), 1200),
           pg_catalog.current_setting('max_worker_processes')::INT
    INTO v_global_max_workers, v_def_srv_workers, v_hard_cap_srv_workers, v_def_proc_timeout_sec, v_max_worker_processes;

    v_eff_max_workers := COALESCE(p_max_workers, LEAST(10, v_global_max_workers));

    IF v_eff_max_workers < 1 OR v_eff_max_workers > v_global_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [CONCURRENCIA]: Workers solicitados (%) fuera del rango permitido [1 - %] en fdw.config.',
            v_eff_max_workers, v_global_max_workers;
    END IF;

    IF v_max_worker_processes <= v_eff_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [KERNEL]: max_worker_processes (%) debe ser mayor a los workers solicitados (%).',
            v_max_worker_processes, v_eff_max_workers;
    END IF;

    v_vault_key := COALESCE(NULLIF(p_vault_key, ''), NULLIF(pg_catalog.current_setting('fdw.vault_key', true), ''));
    IF v_vault_key IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [SEGURIDAD]: Llave de bóveda no proporcionada (p_vault_key o SET fdw.vault_key).';
    END IF;

    -- Validar credenciales únicas de servidores activos con driver instalado y habilitado en alcance
    FOR r_cred IN
        SELECT DISTINCT l.id_credential, l.auth_user, l.auth_password, l.is_active
        FROM fdw.cat_servers s
        JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
        JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
        WHERE s.is_active           = TRUE
          AND d.is_supported        = TRUE
          AND d.is_driver_installed = TRUE
          AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
          AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
    LOOP
        IF NOT r_cred.is_active THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La credencial id_credential=% (%) asignada a servidores en alcance está inactiva.',
                r_cred.id_credential, r_cred.auth_user;
        END IF;

        BEGIN
            PERFORM fdw.pgp_sym_decrypt(r_cred.auth_password, v_vault_key);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La llave proporcionada no pudo descifrar id_credential=% (%): %',
                r_cred.id_credential, r_cred.auth_user, SQLERRM;
        END;
    END LOOP;

    -- Propagar llave en GUC de sesión padre para que pg_background la herede en sentencia única CALL
    PERFORM pg_catalog.set_config('fdw.vault_key', v_vault_key, false);

    -- 2. Ejecutar protocolo Self-Healing sobre jobs huérfanos previos
    FOR v_orphaned_job IN (
        SELECT j.job_id
        FROM fdw.jobs j
        WHERE j.status = 'RUNNING'
          AND NOT EXISTS (
              SELECT 1 FROM pg_catalog.pg_stat_activity a
              WHERE a.pid = j.orchestrator_pid
                AND a.pid <> pg_catalog.pg_backend_pid()
                AND a.state <> 'idle'
          )
          AND NOT EXISTS (
              SELECT 1 FROM fdw.job_tasks t
              JOIN pg_catalog.pg_stat_activity a ON a.pid = t.child_pid
              WHERE t.job_id = j.job_id
                AND t.status = 'RUNNING'
                AND a.backend_type = 'pg_background'
          )
        FOR UPDATE OF j SKIP LOCKED
    ) LOOP
        UPDATE fdw.job_tasks
        SET status    = 'ABORTED_ORPHAN',
            ended_at  = pg_catalog.clock_timestamp(),
            error_log = 'Orchestrator backend terminated unexpectedly before task completion.'
        WHERE job_id = v_orphaned_job.job_id
          AND status IN ('PENDING', 'RUNNING');

        UPDATE fdw.jobs
        SET status          = 'ABORTED_ORPHAN',
            ended_at        = pg_catalog.clock_timestamp(),
            tasks_succeeded = (SELECT pg_catalog.count(*) FROM fdw.job_tasks WHERE job_id = v_orphaned_job.job_id AND status = 'SUCCESS'),
            tasks_failed    = (SELECT pg_catalog.count(*) FROM fdw.job_tasks WHERE job_id = v_orphaned_job.job_id AND status <> 'SUCCESS')
        WHERE job_id = v_orphaned_job.job_id;

        v_healed_count := v_healed_count + 1;
        IF p_verbose THEN
            RAISE WARNING '[SELF-HEALING] Job huérfano # % cerrado como ABORTED_ORPHAN.', v_orphaned_job.job_id;
        END IF;
    END LOOP;
    COMMIT;

    -- 3. Registrar cabecera maestra del Job en fdw.jobs
    v_execution_params := pg_catalog.jsonb_build_object(
        'run_date',               p_run_date,
        'schedule_code',          p_schedule_code,
        'server_ids_filter',      p_server_ids,
        'query_ids_filter',       p_query_ids,
        'environment_filter',     p_environment,
        'max_workers',            v_eff_max_workers,
        'default_srv_workers',    v_def_srv_workers,
        'hard_cap_srv_workers',   v_hard_cap_srv_workers,
        'default_proc_timeout',   v_def_proc_timeout_sec,
        'require_healthy',        p_require_healthy,
        'cutoff_time',            p_cutoff_time,
        'kill_active_on_cutoff',  p_kill_active_on_cutoff,
        'consolidate_snapshots',  p_consolidate_snapshots,
        'pg_background_version',  v_ext_version,
        'pg_background_schema',   v_ext_schema
    );

    INSERT INTO fdw.jobs (
        job_type, run_date, schedule_filter, orchestrator_pid, execution_params, status
    ) VALUES (
        CASE
            WHEN p_query_ids IS NOT NULL THEN 'CUSTOM_QUERY_PIPELINE'
            WHEN p_schedule_code IS NOT NULL THEN 'SCHEDULE_' || pg_catalog.upper(p_schedule_code)
            ELSE 'FULL_AUTO_PIPELINE'
        END,
        p_run_date,
        NULLIF(pg_catalog.upper(pg_catalog.btrim(p_schedule_code)), ''),
        pg_catalog.pg_backend_pid(),
        v_execution_params,
        'RUNNING'
    )
    RETURNING job_id INTO v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[DBA SQUAD - ORCHESTRATOR] Job #% iniciado (PID: % | pg_background % en %)',
            v_job_id, pg_catalog.pg_backend_pid(), v_ext_version, v_ext_schema;
        RAISE INFO 'Fecha Agenda: % | Ciclo: % | Workers: % | Default/Srv: % (Cap: %) | ProcTimeoutDefault: %s',
            p_run_date, COALESCE(p_schedule_code, CASE WHEN p_query_ids IS NOT NULL THEN 'FILTERED_QUERIES' ELSE 'AUTO (ALL DUE)' END),
            v_eff_max_workers, v_def_srv_workers, v_hard_cap_srv_workers, v_def_proc_timeout_sec;
        RAISE INFO '=========================================================================';
    END IF;

    -- 4. Poblar cola de recolección en fdw.job_tasks desde fdw.fn_get_scheduled_queries
    INSERT INTO fdw.job_tasks (
        job_id, task_phase, id_server, ip_server, port,
        id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
    )
    SELECT v_job_id,
           'COLLECTION',
           sq.id_server,
           sq.ip_server,
           sq.port,
           sq.id_query,
           sq.query_name,
           sq.target_db_name,
           sq.schedule_code,
           sq.priority,
           COALESCE(sq.process_timeout_sec, v_def_proc_timeout_sec),
           'PENDING'
    FROM fdw.fn_get_scheduled_queries(
        p_run_date        => p_run_date,
        p_schedule_code   => p_schedule_code,
        p_server_ids      => p_server_ids,
        p_environment     => p_environment,
        p_require_healthy => p_require_healthy,
        p_query_ids       => p_query_ids
    ) sq
    ORDER BY sq.priority ASC, sq.id_server ASC, sq.id_query ASC, sq.target_db_name ASC;

    GET DIAGNOSTICS v_total_tasks = ROW_COUNT;

    UPDATE fdw.jobs
    SET total_tasks = v_total_tasks
    WHERE job_id = v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '[COLLECTION] Encoladas % tareas para %...', v_total_tasks, p_run_date;
    END IF;

    -- 5. Bucle de despacho concurrente, timeout guardián OS y cosecha forense por task_id
    LOOP
        -- 5.A Cosechar workers terminados (COMMIT agrupado al cierre de la pasada)
        FOR r_finished IN
            SELECT task_id, child_pid, child_cookie, id_server, ip_server, port,
                   id_query, query_name, target_db_name
            FROM fdw.job_tasks
            WHERE job_id     = v_job_id
              AND task_phase = 'COLLECTION'
              AND status     = 'RUNNING'
              AND child_pid NOT IN (
                  SELECT pid FROM pg_catalog.pg_stat_activity WHERE backend_type = 'pg_background'
              )
        LOOP
            BEGIN
                IF v_is_v2 THEN
                    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1, $2) AS (result text)', v_ext_schema)
                    USING r_finished.child_pid, r_finished.child_cookie;
                ELSE
                    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1) AS (result text)', v_ext_schema)
                    USING r_finished.child_pid;
                END IF;

                SELECT (COUNT(*) > 0),
                       BOOL_OR(status <> 'OK'),
                       MAX(error_msg) FILTER (WHERE status <> 'OK')
                INTO v_log_has_rows, v_log_has_err, v_log_err
                FROM fdw.log_exec_query
                WHERE task_id = r_finished.task_id;

                IF v_log_has_rows AND NOT COALESCE(v_log_has_err, FALSE) THEN
                    UPDATE fdw.job_tasks
                    SET status   = 'SUCCESS',
                        ended_at = pg_catalog.clock_timestamp()
                    WHERE task_id = r_finished.task_id;
                    v_success_count := v_success_count + 1;

                    IF p_verbose THEN
                        RAISE INFO '    [✓] TASK #% OK -> %:% | BD=% | Query=%',
                            r_finished.task_id, r_finished.ip_server, r_finished.port,
                            r_finished.target_db_name, r_finished.query_name;
                    END IF;
                ELSE
                    UPDATE fdw.job_tasks
                    SET status    = 'FAILED',
                        ended_at  = pg_catalog.clock_timestamp(),
                        error_log = COALESCE(v_log_err, 'Fallo de validación temprana o ejecución (ver WARNING/catálogo).')
                    WHERE task_id = r_finished.task_id;
                    v_failed_count := v_failed_count + 1;

                    IF p_verbose THEN
                        RAISE WARNING '    [X] TASK #% FAILED -> %:% | BD=% | Query=% | Motivo: %',
                            r_finished.task_id, r_finished.ip_server, r_finished.port,
                            r_finished.target_db_name, r_finished.query_name,
                            left(regexp_replace(COALESCE(v_log_err, 'Ver WARNING'), '\s+', ' ', 'g'), 130);
                    END IF;
                END IF;

            EXCEPTION WHEN OTHERS THEN
                UPDATE fdw.job_tasks
                SET status    = 'FAILED',
                    ended_at  = pg_catalog.clock_timestamp(),
                    error_log = SQLERRM
                WHERE task_id = r_finished.task_id;
                v_failed_count := v_failed_count + 1;

                IF p_verbose THEN
                    RAISE WARNING '    [X] TASK #% WORKER CRASH -> %:% | Query=% | Error: %',
                        r_finished.task_id, r_finished.ip_server, r_finished.port, r_finished.query_name,
                        left(regexp_replace(SQLERRM, '\s+', ' ', 'g'), 130);
                END IF;

                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema)
                        USING r_finished.child_pid, r_finished.child_cookie;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema)
                        USING r_finished.child_pid;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    NULL;
                END;
            END;
        END LOOP;
        COMMIT;

        -- 5.B Timeout guardián a nivel de proceso OS (COMMIT agrupado al cierre de la pasada)
        FOR r_timed_out IN
            SELECT task_id, child_pid, child_cookie, ip_server, port, query_name, target_db_name, process_timeout_sec
            FROM fdw.job_tasks
            WHERE job_id              = v_job_id
              AND task_phase          = 'COLLECTION'
              AND status              = 'RUNNING'
              AND process_timeout_sec > 0
              AND EXTRACT(EPOCH FROM (pg_catalog.clock_timestamp() - started_at)) >= process_timeout_sec
        LOOP
            BEGIN
                PERFORM pg_catalog.pg_cancel_backend(r_timed_out.child_pid);
                PERFORM pg_catalog.pg_sleep(0.3);
                IF EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE pid = r_timed_out.child_pid) THEN
                    PERFORM pg_catalog.pg_terminate_backend(r_timed_out.child_pid);
                END IF;

                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema)
                        USING r_timed_out.child_pid, r_timed_out.child_cookie;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema)
                        USING r_timed_out.child_pid;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    NULL;
                END;
            EXCEPTION WHEN OTHERS THEN
                NULL;
            END;

            UPDATE fdw.job_tasks
            SET status    = 'TIMED_OUT',
                ended_at  = pg_catalog.clock_timestamp(),
                error_log = format('Worker terminado por exceder process_timeout_sec (%ss).', r_timed_out.process_timeout_sec)
            WHERE task_id = r_timed_out.task_id;

            v_failed_count := v_failed_count + 1;
            IF p_verbose THEN
                RAISE WARNING '    [TIMEOUT] TASK #% -> %:% | BD=% | Query=% excedió %s -> Worker terminado.',
                    r_timed_out.task_id, r_timed_out.ip_server, r_timed_out.port,
                    r_timed_out.target_db_name, r_timed_out.query_name, r_timed_out.process_timeout_sec;
            END IF;
        END LOOP;
        COMMIT;

        -- 5.C Control de hora límite (Cutoff Time)
        IF p_cutoff_time IS NOT NULL AND (pg_catalog.clock_timestamp()::TIME) >= p_cutoff_time THEN
            UPDATE fdw.job_tasks
            SET status    = 'SKIPPED_TIME_LIMIT',
                ended_at  = pg_catalog.clock_timestamp(),
                error_log = 'Cutoff time reached while task was PENDING.'
            WHERE job_id = v_job_id
              AND status = 'PENDING';
            COMMIT;

            IF p_kill_active_on_cutoff THEN
                FOR r_finished IN
                    SELECT task_id, child_pid, child_cookie, ip_server, query_name
                    FROM fdw.job_tasks
                    WHERE job_id = v_job_id
                      AND status = 'RUNNING'
                LOOP
                    BEGIN
                        PERFORM pg_catalog.pg_cancel_backend(r_finished.child_pid);
                        PERFORM pg_catalog.pg_sleep(0.5);
                        IF EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE pid = r_finished.child_pid) THEN
                            PERFORM pg_catalog.pg_terminate_backend(r_finished.child_pid);
                        END IF;

                        BEGIN
                            IF v_is_v2 THEN
                                EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema)
                                USING r_finished.child_pid, r_finished.child_cookie;
                            ELSE
                                EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema)
                                USING r_finished.child_pid;
                            END IF;
                        EXCEPTION WHEN OTHERS THEN
                            NULL;
                        END;

                        UPDATE fdw.job_tasks
                        SET status    = 'ABORTED_BY_CUTOFF',
                            ended_at  = pg_catalog.clock_timestamp(),
                            error_log = 'Worker terminado forzosamente al alcanzar p_cutoff_time.'
                        WHERE task_id = r_finished.task_id;
                    EXCEPTION WHEN OTHERS THEN
                        UPDATE fdw.job_tasks
                        SET status    = 'ABORTED_BY_CUTOFF',
                            ended_at  = pg_catalog.clock_timestamp(),
                            error_log = SQLERRM
                        WHERE task_id = r_finished.task_id;
                    END;
                END LOOP;
                COMMIT;
            END IF;
        END IF;

        SELECT pg_catalog.count(*) INTO v_active_workers
        FROM fdw.job_tasks
        WHERE job_id = v_job_id AND task_phase = 'COLLECTION' AND status = 'RUNNING';

        SELECT pg_catalog.count(*) INTO v_pending_tasks
        FROM fdw.job_tasks
        WHERE job_id = v_job_id AND task_phase = 'COLLECTION' AND status = 'PENDING';

        EXIT WHEN (v_active_workers = 0 AND v_pending_tasks = 0);

        -- 5.D Despachador concurrente (t.ip_server directo para soportar IP y DNS)
        WHILE v_active_workers < v_eff_max_workers AND v_pending_tasks > 0 LOOP
            IF p_cutoff_time IS NOT NULL AND (pg_catalog.clock_timestamp()::TIME) >= p_cutoff_time THEN
                EXIT;
            END IF;

            SELECT t.task_id, t.id_server, t.ip_server, t.port,
                   t.id_query, t.query_name, t.target_db_name
            INTO v_task_id, v_srv_id, v_ip_text, v_port, v_qry_id, v_qry_name, v_target_db
            FROM fdw.job_tasks t
            JOIN fdw.cat_servers s ON s.id_server = t.id_server
            WHERE t.job_id     = v_job_id
              AND t.task_phase = 'COLLECTION'
              AND t.status     = 'PENDING'
              AND (
                  SELECT pg_catalog.count(*)
                  FROM fdw.job_tasks r
                  WHERE r.job_id    = v_job_id
                    AND r.id_server = t.id_server
                    AND r.status    = 'RUNNING'
              ) < LEAST(
                  GREATEST(COALESCE((s.custom_params ->> 'max_workers')::INT, v_def_srv_workers), 1),
                  v_hard_cap_srv_workers
              )
            ORDER BY t.priority ASC, t.task_id ASC
            LIMIT 1;

            EXIT WHEN v_task_id IS NULL;

            v_worker_sql := pg_catalog.format(
                'CALL fdw.sp_execute_remote_query(%s, %s, %L, NULL, FALSE, %s);',
                v_srv_id, v_qry_id, v_target_db, v_task_id
            );

            UPDATE fdw.job_tasks
            SET status     = 'RUNNING',
                started_at = pg_catalog.clock_timestamp()
            WHERE task_id = v_task_id;

            BEGIN
                IF v_is_v2 THEN
                    EXECUTE pg_catalog.format('SELECT pid, cookie FROM %I.pg_background_launch($1)', v_ext_schema)
                    INTO v_child_pid, v_child_cookie
                    USING v_worker_sql;
                ELSE
                    EXECUTE pg_catalog.format('SELECT %I.pg_background_launch($1)', v_ext_schema)
                    INTO v_child_pid
                    USING v_worker_sql;
                    v_child_cookie := NULL;
                END IF;

                UPDATE fdw.job_tasks
                SET child_pid    = v_child_pid,
                    child_cookie = v_child_cookie
                WHERE task_id = v_task_id;

                IF p_verbose THEN
                    RAISE INFO '    [>] DISPATCH TASK #% -> PID=% | %:% | BD=% | Query=%',
                        v_task_id, v_child_pid, v_ip_text, v_port, v_target_db, v_qry_name;
                END IF;

                v_active_workers := v_active_workers + 1;
                v_pending_tasks  := v_pending_tasks - 1;
            EXCEPTION WHEN OTHERS THEN
                UPDATE fdw.job_tasks
                SET status    = 'FAILED',
                    ended_at  = pg_catalog.clock_timestamp(),
                    error_log = 'pg_background_launch error: ' || SQLERRM
                WHERE task_id = v_task_id;
                v_failed_count  := v_failed_count + 1;
                v_pending_tasks := v_pending_tasks - 1;
            END;

            v_task_id := NULL;
        END LOOP;
        COMMIT;

        PERFORM pg_catalog.pg_sleep(0.5);
    END LOOP;

    -- 6. Cierre del Job, consolidación de snapshots vigentes y limpieza opcional de historial
    IF v_is_v2 THEN
        BEGIN
            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach_all()', v_ext_schema);
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
    END IF;

    IF p_consolidate_snapshots AND v_success_count > 0 THEN
        CALL fdw.sp_consolidate_current_snapshots(
            p_job_id          => v_job_id,
            p_id_target_table => NULL,
            p_verbose         => p_verbose
        );
    END IF;

    UPDATE fdw.jobs
    SET total_tasks     = v_total_tasks,
        tasks_succeeded = v_success_count,
        tasks_failed    = v_failed_count,
        ended_at        = pg_catalog.clock_timestamp(),
        status          = CASE
            WHEN EXISTS (SELECT 1 FROM fdw.job_tasks WHERE job_id = v_job_id AND status IN ('SKIPPED_TIME_LIMIT', 'ABORTED_BY_CUTOFF'))
                THEN 'COMPLETED_WITH_CUTOFF'
            WHEN v_failed_count > 0
                THEN 'COMPLETED_WITH_ERRORS'
            ELSE 'COMPLETED'
        END
    WHERE job_id = v_job_id;

    IF NOT p_keep_history THEN
        DELETE FROM fdw.job_tasks WHERE job_id = v_job_id;
    END IF;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[✓] ORQUESTACIÓN FINALIZADA -> Job #% | Total: % | OK: % | Fallidas: % | Duración: %',
            v_job_id, v_total_tasks, v_success_count, v_failed_count, (pg_catalog.clock_timestamp() - v_start_time);
        RAISE INFO '=========================================================================';
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_orchestrate_remote_tasks(DATE, VARCHAR, INT[], VARCHAR, INT, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN, BOOLEAN, BOOLEAN, INT[]) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_orchestrate_remote_tasks(DATE, VARCHAR, INT[], VARCHAR, INT, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN, BOOLEAN, BOOLEAN, INT[]) IS
'¿QUÉ HACE?: Orquestador paralelo que ejecuta las consultas agendadas o filtradas para una fecha y consolida las tablas de fotografía vigente.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Registra el job en fdw.jobs/job_tasks, ingesta datos en tablas destino y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Limpia jobs huérfanos, obtiene tareas desde fn_get_scheduled_queries (con soporte de IP/DNS, p_server_ids y p_query_ids), las despacha en paralelo con pg_background y consolida snapshots.
PARÁMETROS:
- p_run_date (DATE, default CURRENT_DATE): Fecha de agenda a ejecutar.
- p_schedule_code (VARCHAR, default NULL): NULL = Todos los ciclos | Valor = Fuerza solo ese ciclo.
- p_server_ids (INT[], default NULL): NULL = Todos los servidores activos | Arreglo INT[] = Solo esos IDs.
- p_environment (VARCHAR, default NULL): NULL = Todos los ambientes | Ej. PROD, QA, LAB.
- p_max_workers (INT, default NULL): Máximo de workers simultáneos; NULL usa hasta 10.
- p_require_healthy (BOOLEAN, default TRUE): TRUE = Exige salud certificada hoy | FALSE = Usa último inventario conocido sin revisar salud.
- p_cutoff_time (TIME, default NULL): Hora máxima para iniciar nuevas tareas; NULL = Sin límite.
- p_kill_active_on_cutoff (BOOLEAN, default FALSE): TRUE = Mata workers activos al llegar a p_cutoff_time | FALSE = Solo omite pendientes.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL lee SET fdw.vault_key.
- p_keep_history (BOOLEAN, default TRUE): TRUE = Conserva detalle en fdw.job_tasks | FALSE = Limpia tareas del job al terminar.
- p_consolidate_snapshots (BOOLEAN, default TRUE): TRUE = Refresca tablas de foto vigente al cierre | FALSE = Solo ingesta histórica.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso en consola | FALSE = Silencioso.
- p_query_ids (INT[], default NULL): NULL = Todas las consultas elegibles | Arreglo INT[] = Ejecuta en paralelo únicamente las queries indicadas.';




/* =========================================================================================
   NOMBRE      : fdw.sp_consolidate_current_snapshots
   ¿QUÉ HACE?  : Actualiza las tablas de "fotografía vigente" (<esquema>.<tabla>) combinando
                 en una sola pasada atómica los datos nuevos recolectados hoy tanto por el
                 orquestador (PULL) como por los agentes BASH (PUSH), conservando los datos
                 previos de los servidores que no corrieron hoy.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Actualiza las tablas vigentes, registra
                 el progreso por etapa en fdw.log_snapshot_consolidation y muestra avance en
                 consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 1. Identifica tablas activas con keep_latest_snapshot = TRUE que tuvieron éxito
                    en fdw.job_tasks para p_job_id O envíos OK de agentes (OS_AGENT:...) en
                    fdw.log_exec_query posteriores a la última consolidación exitosa de esa tabla.
                 2. Para cada tabla, construye pg_temp.tmp_ok_servers (ip_server VARCHAR(255) para
                    soportar IP y DNS) uniendo servidores OK del job y servidores OK de agentes.
                 3. Arma la foto en una tabla temporal UNLOGGED (nuevos desde his_* + conservados
                    de otros servidores), ejecuta TRUNCATE + INSERT atómico y corre ANALYZE.
   PARÁMETROS  :
   - p_job_id (BIGINT | Obligatorio):
       ID del job de recolección (fdw.jobs.job_id) cuyos datos exitosos se van a consolidar.
   - p_id_target_table (INT | Default: NULL):
       Permite consolidar una sola tabla específica o todas las que tuvieron actividad.
       - NULL = Consolida todas las tablas vigentes con actividad PULL/PUSH.
       - <id> = Consolida únicamente la tabla indicada (fdw.cat_target_tables.id_target_table).
   - p_verbose (BOOLEAN | Default: FALSE):
       TRUE muestra en pantalla el avance de las 4 etapas por tabla | FALSE silencioso.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_consolidate_current_snapshots(
    IN p_job_id          BIGINT,
    IN p_id_target_table INT     DEFAULT NULL,
    IN p_verbose         BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_batch_t0          TIMESTAMPTZ := clock_timestamp();
    v_t0                TIMESTAMPTZ;
    v_step_t0           TIMESTAMPTZ;
    r_tbl               RECORD;
    v_total_tables      INT := 0;
    v_table_seq         INT := 0;
    v_pct_overall       NUMERIC(5,2);
    v_consolidation_id  BIGINT;
    v_hist_table        TEXT;
    v_stage_table       TEXT;
    v_data_cols         TEXT;
    v_ok_servers_cnt    INT;
    v_rows_new          BIGINT;
    v_rows_kept         BIGINT;
    v_sql               TEXT;
BEGIN
    -- 1. Configurar entorno y validar existencia del job
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    IF NOT EXISTS (SELECT 1 FROM fdw.jobs WHERE job_id = p_job_id) THEN
        RAISE EXCEPTION 'CRITICAL [CONSOLIDATE]: No existe job_id=% en fdw.jobs.', p_job_id;
    END IF;

    -- 2. Detectar tablas vigentes con actividad PULL en p_job_id o PUSH (OS_AGENT:...) pendiente de consolidar
    INSERT INTO fdw.log_snapshot_consolidation (
        job_id, id_target_table, target_schema, target_table, hist_table,
        table_seq, total_tables, current_stage, stage_updated_at
    )
    SELECT
        p_job_id,
        u.id_target_table,
        u.target_schema,
        u.target_table,
        'his_' || u.target_table,
        ROW_NUMBER() OVER (ORDER BY u.id_target_table),
        COUNT(*) OVER (),
        'PENDING',
        clock_timestamp()
    FROM (
        -- 2.A Tablas con ejecuciones exitosas del orquestador (PULL)
        SELECT DISTINCT
               tt.id_target_table,
               tt.target_schema,
               tt.target_table
        FROM fdw.job_tasks jt
        JOIN fdw.cat_queries q        ON q.id_query         = jt.id_query
        JOIN fdw.cat_target_tables tt ON tt.id_target_table = q.id_target_table
        WHERE jt.job_id               = p_job_id
          AND jt.task_phase           = 'COLLECTION'
          AND jt.status               = 'SUCCESS'
          AND tt.keep_latest_snapshot = TRUE
          AND tt.is_active            = TRUE
          AND (p_id_target_table IS NULL OR tt.id_target_table = p_id_target_table)

        UNION

        -- 2.B Tablas con ingestas exitosas de agentes BASH (PUSH) posteriores a su última consolidación
        SELECT DISTINCT
               tt.id_target_table,
               tt.target_schema,
               tt.target_table
        FROM fdw.cat_target_tables tt
        JOIN fdw.log_exec_query leq
          ON leq.task_id IS NULL
         AND leq.status  = 'OK'
         AND lower(leq.db_name) = lower('OS_AGENT:' || tt.target_schema || '.' || tt.target_table)
        WHERE tt.keep_latest_snapshot = TRUE
          AND tt.is_active            = TRUE
          AND (p_id_target_table IS NULL OR tt.id_target_table = p_id_target_table)
          AND leq.start_time > COALESCE(
              (SELECT MAX(lsc.started_at)
               FROM fdw.log_snapshot_consolidation lsc
               WHERE lsc.id_target_table = tt.id_target_table
                 AND lsc.current_stage   = 'COMPLETED'
                 AND lsc.job_id          <> p_job_id),
              clock_timestamp() - INTERVAL '24 hours'
          )
    ) u
    ON CONFLICT (job_id, id_target_table) DO UPDATE
    SET table_seq        = EXCLUDED.table_seq,
        total_tables     = EXCLUDED.total_tables,
        current_stage    = 'PENDING',
        ok_servers_cnt   = 0,
        rows_new         = 0,
        rows_kept        = 0,
        started_at       = NULL,
        stage_updated_at = clock_timestamp(),
        ended_at         = NULL,
        error_msg        = NULL;

    GET DIAGNOSTICS v_total_tables = ROW_COUNT;
    COMMIT;

    IF v_total_tables = 0 THEN
        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT] Job #% -> No hay tablas con keep_latest_snapshot=TRUE pendientes de consolidación.', p_job_id;
        END IF;
        RETURN;
    END IF;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[SNAPSHOT CONSOLIDATION] Job #% -> Iniciando consolidación de % tabla(s) vigentes...',
            p_job_id, v_total_tables;
        RAISE INFO 'Monitoreo en vivo desde otra sesión: SELECT * FROM fdw.vw_snapshot_progress WHERE job_id = %;', p_job_id;
        RAISE INFO '=========================================================================';
    END IF;

    -- 3. Procesar cada tabla en una sola pasada atómica (UNLOGGED -> TRUNCATE + INSERT -> ANALYZE)
    FOR r_tbl IN
        SELECT consolidation_id,
               id_target_table,
               target_schema,
               target_table,
               hist_table,
               table_seq,
               total_tables
        FROM fdw.log_snapshot_consolidation
        WHERE job_id = p_job_id
        ORDER BY table_seq ASC
    LOOP
        v_t0               := clock_timestamp();
        v_consolidation_id := r_tbl.consolidation_id;
        v_table_seq        := r_tbl.table_seq;
        v_hist_table       := r_tbl.hist_table;
        v_rows_new         := 0;
        v_rows_kept        := 0;
        v_ok_servers_cnt   := 0;
        v_stage_table      := pg_catalog.format('_stage_%s_%s', r_tbl.target_table, pg_catalog.pg_backend_pid());

        -- 3.1 Garantizar que la tabla vigente exista físicamente antes de consolidar
        IF NOT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = r_tbl.target_schema
              AND c.relname = r_tbl.target_table
              AND c.relkind = 'r'
        ) THEN
            PERFORM fdw.fn_provision_target_table(p_id_target_table => r_tbl.id_target_table, p_verbose => FALSE);
        END IF;

        -- 3.2 Construir lista de columnas de negocio
        SELECT string_agg(pg_catalog.format('%I', c.column_name), ', ' ORDER BY c.column_order)
        INTO v_data_cols
        FROM fdw.cat_target_columns c
        WHERE c.id_target_table = r_tbl.id_target_table
          AND lower(c.column_name) NOT IN ('id', 'ip_server', 'port', 'date_insert');

        -- 3.3 Identificar servidores (ip_server VARCHAR(255), port) exitosos de PULL (p_job_id) y PUSH (OS_AGENT:...)
        DROP TABLE IF EXISTS pg_temp.tmp_ok_servers;
        CREATE TEMP TABLE IF NOT EXISTS pg_temp.tmp_ok_servers (
            ip_server   VARCHAR(255) NOT NULL,
            port        INT          NOT NULL,
            min_start   TIMESTAMPTZ  NOT NULL,
            PRIMARY KEY (ip_server, port)
        );

        INSERT INTO pg_temp.tmp_ok_servers (ip_server, port, min_start)
        SELECT combined.ip_server,
               combined.port,
               MAX(combined.last_start)
        FROM (
            -- Servidores PULL cuya ejecución completa en este job terminó en OK
            SELECT jt.ip_server,
                   jt.port,
                   MIN(leq.start_time) AS last_start
            FROM fdw.job_tasks jt
            JOIN fdw.cat_queries q      ON q.id_query  = jt.id_query
            JOIN fdw.log_exec_query leq ON leq.task_id = jt.task_id
            WHERE jt.job_id         = p_job_id
              AND jt.task_phase     = 'COLLECTION'
              AND q.id_target_table = r_tbl.id_target_table
            GROUP BY jt.ip_server, jt.port
            HAVING COUNT(*) FILTER (WHERE leq.status = 'OK') > 0
               AND COUNT(*) FILTER (WHERE leq.status <> 'OK') = 0
               AND COUNT(*) FILTER (WHERE jt.status <> 'SUCCESS') = 0

            UNION ALL

            -- Servidores PUSH (agentes BASH) que reportaron OK desde la última consolidación exitosa
            SELECT s.ip_server,
                   s.port,
                   MAX(leq.start_time) AS last_start
            FROM fdw.log_exec_query leq
            JOIN fdw.cat_servers s ON s.id_server = leq.id_server
            WHERE leq.task_id IS NULL
              AND leq.status  = 'OK'
              AND lower(leq.db_name) = lower('OS_AGENT:' || r_tbl.target_schema || '.' || r_tbl.target_table)
              AND leq.start_time > COALESCE(
                  (SELECT MAX(lsc.started_at)
                   FROM fdw.log_snapshot_consolidation lsc
                   WHERE lsc.id_target_table = r_tbl.id_target_table
                     AND lsc.current_stage   = 'COMPLETED'
                     AND lsc.job_id          <> p_job_id),
                  clock_timestamp() - INTERVAL '24 hours'
              )
            GROUP BY s.ip_server, s.port
        ) combined
        GROUP BY combined.ip_server, combined.port;

        SELECT COUNT(*) INTO v_ok_servers_cnt FROM pg_temp.tmp_ok_servers;

        IF v_ok_servers_cnt = 0 THEN
            UPDATE fdw.log_snapshot_consolidation
            SET current_stage    = 'COMPLETED',
                ok_servers_cnt   = 0,
                started_at       = v_t0,
                stage_updated_at = clock_timestamp(),
                ended_at         = clock_timestamp(),
                error_msg        = 'Sin servidores con ejecución completa en status=OK para refrescar.'
            WHERE consolidation_id = v_consolidation_id;
            COMMIT;

            IF p_verbose THEN
                RAISE INFO '[SNAPSHOT %/%] %.% -> Omitida (0 servidores completos en OK en este job/ventana).',
                    v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table;
            END IF;
            CONTINUE;
        END IF;

        -- =========================================================================
        -- ETAPA 1/4: BUILDING_STAGE_NEW (Extraer hoy desde his_* hacia UNLOGGED)
        -- =========================================================================
        v_step_t0 := clock_timestamp();
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'BUILDING_STAGE_NEW',
            ok_servers_cnt   = v_ok_servers_cnt,
            started_at       = v_t0,
            stage_updated_at = v_step_t0
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% (Servidores OK: %) -> [1/4 BUILDING_STAGE_NEW] Cargando datos de hoy desde %.% en UNLOGGED...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table,
                v_ok_servers_cnt, r_tbl.target_schema, v_hist_table;
        END IF;

        EXECUTE pg_catalog.format('DROP TABLE IF EXISTS %I.%I;', r_tbl.target_schema, v_stage_table);
        EXECUTE pg_catalog.format(
            'CREATE UNLOGGED TABLE %I.%I (LIKE %I.%I INCLUDING DEFAULTS INCLUDING IDENTITY);',
            r_tbl.target_schema, v_stage_table, r_tbl.target_schema, r_tbl.target_table
        );

        v_sql := pg_catalog.format(
            'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
            'SELECT h.ip_server, h.port, %s, h.date_insert ' ||
            'FROM %I.%I h ' ||
            'JOIN pg_temp.tmp_ok_servers ok ' ||
            '  ON ok.ip_server = h.ip_server AND ok.port = h.port ' ||
            'WHERE h.date_insert >= ok.min_start;',
            r_tbl.target_schema, v_stage_table, v_data_cols,
            v_data_cols,
            r_tbl.target_schema, v_hist_table
        );
        EXECUTE v_sql;
        GET DIAGNOSTICS v_rows_new = ROW_COUNT;

        -- =========================================================================
        -- ETAPA 2/4: BUILDING_STAGE_KEPT (Preservar servidores no ejecutados hoy)
        -- =========================================================================
        v_step_t0 := clock_timestamp();
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'BUILDING_STAGE_KEPT',
            rows_new         = v_rows_new,
            stage_updated_at = v_step_t0
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% -> [2/4 BUILDING_STAGE_KEPT] Filas nuevas=% | Preservando servidores previos en UNLOGGED...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table, v_rows_new;
        END IF;

        v_sql := pg_catalog.format(
            'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
            'SELECT cur.ip_server, cur.port, %s, cur.date_insert ' ||
            'FROM %I.%I cur ' ||
            'WHERE NOT EXISTS (' ||
            '    SELECT 1 FROM pg_temp.tmp_ok_servers ok ' ||
            '    WHERE ok.ip_server = cur.ip_server AND ok.port = cur.port' ||
            ');',
            r_tbl.target_schema, v_stage_table, v_data_cols,
            v_data_cols,
            r_tbl.target_schema, r_tbl.target_table
        );
        EXECUTE v_sql;
        GET DIAGNOSTICS v_rows_kept = ROW_COUNT;

        -- =========================================================================
        -- ETAPA 3/4: SWAPPING_TRUNCATE (TRUNCATE + Carga atómica conservando OID)
        -- =========================================================================
        v_step_t0 := clock_timestamp();
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'SWAPPING_TRUNCATE',
            rows_kept        = v_rows_kept,
            stage_updated_at = v_step_t0
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% -> [3/4 SWAPPING_TRUNCATE] Filas conservadas=% | Ejecutando TRUNCATE + carga atómica (%) filas totales...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table,
                v_rows_kept, (v_rows_new + v_rows_kept);
        END IF;

        EXECUTE pg_catalog.format('TRUNCATE TABLE %I.%I RESTART IDENTITY;', r_tbl.target_schema, r_tbl.target_table);

        v_sql := pg_catalog.format(
            'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
            'SELECT ip_server, port, %s, date_insert FROM %I.%I;',
            r_tbl.target_schema, r_tbl.target_table, v_data_cols,
            v_data_cols, r_tbl.target_schema, v_stage_table
        );
        EXECUTE v_sql;

        EXECUTE pg_catalog.format('DROP TABLE IF EXISTS %I.%I;', r_tbl.target_schema, v_stage_table);

        -- =========================================================================
        -- ETAPA 4/4: ANALYZING (Actualizar estadísticas del optimizador)
        -- =========================================================================
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'ANALYZING',
            stage_updated_at = clock_timestamp()
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% -> [4/4 ANALYZING] Actualizando estadísticas de tabla vigente...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table;
        END IF;

        EXECUTE pg_catalog.format('ANALYZE %I.%I;', r_tbl.target_schema, r_tbl.target_table);

        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'COMPLETED',
            stage_updated_at = clock_timestamp(),
            ended_at         = clock_timestamp()
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        v_pct_overall := round((v_table_seq::NUMERIC / v_total_tables::NUMERIC) * 100.0, 2);

        IF p_verbose THEN
            RAISE INFO '[✓] [SNAPSHOT %/% | %%%] %.% consolidada -> Servidores OK: % | Nuevas: % | Conservadas: % | Duración: %',
                v_table_seq, v_total_tables, v_pct_overall,
                r_tbl.target_schema, r_tbl.target_table,
                v_ok_servers_cnt, v_rows_new, v_rows_kept, (clock_timestamp() - v_t0);
        END IF;
    END LOOP;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[✓] CONSOLIDACIÓN DE SNAPSHOTS FINALIZADA -> Job #% | Tablas procesadas: % | Duración total: %',
            p_job_id, v_total_tables, (clock_timestamp() - v_batch_t0);
        RAISE INFO '=========================================================================';
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_consolidate_current_snapshots(BIGINT, INT, BOOLEAN) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_consolidate_current_snapshots(BIGINT, INT, BOOLEAN) IS
'¿QUÉ HACE?: Refresca las tablas de fotografía vigente combinando en una sola pasada atómica los datos nuevos PULL del job y los PUSH de agentes BASH (OS_AGENT:...), conservando los vigentes previos de otros servidores.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Actualiza las tablas vigentes, audita en fdw.log_snapshot_consolidation y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Identifica tablas vigentes con actividad PULL en job_tasks o PUSH OK en log_exec_query posteriores a la última consolidación, arma tmp_ok_servers (ip_server VARCHAR(255)) unido, construye el snapshot en una tabla UNLOGGED, reemplaza con TRUNCATE + INSERT y ejecuta ANALYZE.
PARÁMETROS:
- p_job_id (BIGINT, obligatorio): ID del job en fdw.jobs a consolidar.
- p_id_target_table (INT, default NULL): NULL = Consolida todas las tablas con actividad | ID = Solo esa tabla destino.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso por etapa en consola | FALSE = Silencioso.';



--  Instalacion de auditorias para tablas sencibles 
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_servers',              p_pk_col :='id_server',        p_events :='all');
-- SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_logins',               p_pk_col :='id_credential',    p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_queries',              p_pk_col :='id_query',         p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_target_columns',       p_pk_col :='id_column',        p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_target_tables',        p_pk_col :='id_target_table',  p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='config',                   p_pk_col :='id_config',        p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_dbms',                 p_pk_col :='id_dbms',          p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_query_schedules',      p_pk_col :='id_query_schedule',p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_schedules',            p_pk_col :='id_schedule',      p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='prttb', p_table :='ctl_partition_policy',     p_pk_col :='id_policy',        p_events :='all');
-- SELECT audit.pg_deploy_audit_dml( p_schema :='prttb', p_table :='log_partition_management', p_pk_col :='id_log',           p_events :='all');


COMMIT;
