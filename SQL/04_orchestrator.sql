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
DROP VIEW IF EXISTS fdw.vw_job_tasks CASCADE;
DROP TABLE IF EXISTS fdw.job_tasks CASCADE;

CREATE TABLE fdw.job_tasks (
    task_id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id              BIGINT       NOT NULL REFERENCES fdw.jobs(job_id) ON DELETE CASCADE,
    task_phase          VARCHAR(20)  NOT NULL CHECK (task_phase IN ('TCP_CHECK', 'SQL_DISCOVERY', 'DB_PROBE', 'COLLECTION')),
    id_server           INT          NOT NULL,
    ip_server           INET         NOT NULL,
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

CREATE INDEX idx_fdw_job_tasks_dispatch
ON fdw.job_tasks (job_id, task_phase, status, priority, task_id);

CREATE INDEX idx_fdw_job_tasks_running_worker
ON fdw.job_tasks (job_id, status, child_pid)
WHERE status = 'RUNNING';

CREATE INDEX idx_fdw_job_tasks_server_active
ON fdw.job_tasks (job_id, id_server)
WHERE status = 'RUNNING';

COMMENT ON TABLE fdw.job_tasks 
IS 'Cola transaccional y bitácora forense de cada worker pg_background con control de timeout por proceso OS.';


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


 
-- =========================================================================================
-- 4. HELPERS ATÓMICOS PARA WORKERS DE DESCUBRIMIENTO (Transacción limpia sin COMMIT redundante)
-- =========================================================================================

-- 4.1 Sonda TCP individual (1 worker = 1 servidor) -> Guarda en fdw.cat_server_health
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
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    SELECT s.id_server, s.ip_server, host(s.ip_server) AS ip_text, s.port, upper(d.name) AS dbms_name
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT status_connect, latency_ms
    INTO v_res
    FROM fdw.pg_tcpcheck(format('%s:%s', v_srv.ip_text, v_srv.port), v_srv.port, p_timeout, 'error')
    LIMIT 1;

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

-- =========================================================================================
-- PARCHE 1: fdw.sp_worker_sql_discovery (Aislamiento exacto por job_id, cero colisión entre corridas)
-- =========================================================================================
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

    -- Identificar el job_id exacto de esta tarea para actualizar únicamente la fila de esta corrida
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
        INSERT INTO fdw.cat_server_health (
            task_id, id_server, ip_server, port, dbms_name,
            tcp_ok, sql_ok, tcp_latency_ms, sql_latency_ms, error_msg
        ) VALUES (
            p_task_id, v_srv.id_server, v_srv.ip_server, v_srv.port, v_srv.dbms_name,
            1,
            CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN 1 ELSE 0 END,
            NULL,
            v_latency_ms,
            CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN NULL ELSE COALESCE(v_err_msg, 'Fallo en SQL Discovery') END
        );
    END IF;
END;
$$;


-- =========================================================================================
-- PARCHE 2: fdw.sp_worker_db_probe (Limpieza atómica CASCADE y cero NOTICE residuales de tds_fdw)
-- =========================================================================================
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
    v_conninfo       TEXT;
    v_srv_md5        TEXT;
    v_ftbl_md5       TEXT;
    v_t0             TIMESTAMPTZ := clock_timestamp();
    v_ok             SMALLINT := 0;
    v_err_msg        TEXT := NULL;
    v_latency_ms     NUMERIC(10,2);
BEGIN
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    -- Silenciar NOTICE internos de tds_fdw y DROP IF EXISTS en workers de prueba
    PERFORM pg_catalog.set_config('client_min_messages', 'warning', true);

    SELECT s.id_server, s.ip_server, host(s.ip_server) AS ip_text, s.port,
           upper(d.name) AS dbms_name, s.custom_params,
           l.auth_user, l.auth_password
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
    JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    v_vault_key      := COALESCE(NULLIF(p_vault_key, ''), NULLIF(current_setting('fdw.vault_key', true), ''));
    v_plain_password := fdw.pgp_sym_decrypt(v_srv.auth_password, v_vault_key);

    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'application_name'), 'SQLMeta Tracker') INTO v_app_name;
    SELECT COALESCE(v_srv.custom_params ->> 'sslmode', (SELECT value FROM fdw.config WHERE name = 'default_sslmode'), 'prefer') INTO v_sslmode;
    SELECT COALESCE(v_srv.custom_params ->> 'tds_version', (SELECT value FROM fdw.config WHERE name = 'tds_version'), '7.4') INTO v_tds_version;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'user_mapping_tds_fdw'), 'postgres') INTO v_user_mapping;

    BEGIN
        IF v_srv.dbms_name = 'POSTGRESQL' THEN
            v_conninfo := format(
                'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
                fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(p_db_name), v_srv.port,
                fdw.fn_escape_conninfo_val(v_srv.ip_text), fdw.fn_escape_conninfo_val(v_srv.auth_user),
                fdw.fn_escape_conninfo_val(v_plain_password), fdw.fn_escape_conninfo_val(v_sslmode), p_timeout
            );

            PERFORM 1 FROM fdw.dblink(v_conninfo, format('SET statement_timeout = %s; SELECT 1;', p_timeout * 1000)) AS t(ok INT);
            v_ok := 1;
        ELSIF v_srv.dbms_name = 'SQLSERVER' THEN
            v_srv_md5  := md5(format('PRB_S|%s|%s|%s|%s', v_srv.id_server, p_db_name, pg_backend_pid(), random()));
            v_ftbl_md5 := md5(format('PRB_T|%s|%s|%s|%s', v_srv.id_server, p_db_name, pg_backend_pid(), random()));

            EXECUTE format(
                'CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set ''UTF-8'');',
                v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, p_db_name, v_tds_version
            );
            EXECUTE format(
                'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);',
                v_user_mapping, v_srv_md5, v_srv.auth_user, v_plain_password
            );
            EXECUTE format(
                'CREATE FOREIGN TABLE "fdw".%I (ok INT) SERVER %I OPTIONS (row_estimate_method ''execute'', query ''SELECT 1 AS ok'');',
                v_ftbl_md5, v_srv_md5
            );

            EXECUTE format('SELECT ok FROM "fdw".%I LIMIT 1;', v_ftbl_md5);
            v_ok := 1;

            -- CASCADE limpia tabla foránea y user mapping atómicamente en un solo paso
            EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5);
        END IF;
    EXCEPTION WHEN OTHERS THEN
        v_ok      := 0;
        v_err_msg := SQLERRM;
        IF v_srv.dbms_name = 'SQLSERVER' AND v_srv_md5 IS NOT NULL THEN
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        END IF;
    END;

    v_latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

    INSERT INTO fdw.cat_db_health (
        task_id, id_server, ip_server, port, db_name, is_reachable, latency_ms, error_msg
    ) VALUES (
        p_task_id, v_srv.id_server, v_srv.ip_server, v_srv.port, p_db_name, v_ok, v_latency_ms, v_err_msg
    );
END;
$$;



-- =========================================================================================
-- 5. ORQUESTADOR 1: DESCUBRIMIENTO Y CERTIFICACIÓN MULTI-SERVIDOR (fdw.sp_orchestrate_discovery)
-- =========================================================================================
CREATE OR REPLACE PROCEDURE fdw.sp_orchestrate_discovery(
    IN p_server_ids             INT[]   DEFAULT NULL,
    IN p_environment            VARCHAR DEFAULT NULL,
    IN p_max_workers            INT     DEFAULT NULL,
    IN p_force_rescan           BOOLEAN DEFAULT FALSE, 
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

    v_tcp_timeout_sec       INT;
    v_sql_timeout_sec       INT;
    v_db_timeout_sec        INT;
    v_vault_key             TEXT;

    v_phase                 TEXT;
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
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    -- 0. Pre-Flight Checks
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
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_tcp_timeout_sec'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_sql_timeout_sec'), 3),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_db_timeout_sec'), 2),
           pg_catalog.current_setting('max_worker_processes')::INT
    INTO v_global_max_workers, v_def_srv_workers, v_hard_cap_srv_workers,
         v_tcp_timeout_sec, v_sql_timeout_sec, v_db_timeout_sec, v_max_worker_processes;

    v_eff_max_workers := COALESCE(p_max_workers, LEAST(15, v_global_max_workers));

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

    PERFORM fdw.pgp_sym_decrypt(auth_password, v_vault_key)
    FROM fdw.cat_logins WHERE is_active = TRUE LIMIT 1;

    -- Propagar llave en GUC de sesión padre para que pg_background la herede en sentencia única CALL
    PERFORM pg_catalog.set_config('fdw.vault_key', v_vault_key, false);

    -- 1. Registrar Cabecera Job Discovery
    v_execution_params := pg_catalog.jsonb_build_object(
        'server_ids',          p_server_ids,
        'environment',         p_environment,
        'max_workers',         v_eff_max_workers,
        'force_rescan',        p_force_rescan,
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
        RAISE INFO '[DBA SQUAD - DISCOVERY] Job #% iniciado | Timeouts: TCP=%s, SQL=%s, DB=%s',
            v_job_id, v_tcp_timeout_sec, v_sql_timeout_sec, v_db_timeout_sec;
        RAISE INFO '=========================================================================';
    END IF;

    -- 2. Embudo Fail-Fast en 3 Fases: TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE
    FOREACH v_phase IN ARRAY ARRAY['TCP_CHECK', 'SQL_DISCOVERY', 'DB_PROBE'] LOOP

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
            -- A. Cosechar workers finalizados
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
                            RAISE WARNING '    [X] [%] %:% | BD=% -> %', v_phase, r_finished.ip_server, r_finished.port, r_finished.target_db_name, COALESCE(v_probe_err, 'Probe failed');
                        END IF;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = SQLERRM WHERE task_id = r_finished.task_id;
                    v_failed_count := v_failed_count + 1;
                    BEGIN
                        IF v_is_v2 THEN
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema) USING r_finished.child_pid, r_finished.child_cookie;
                        ELSE
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema) USING r_finished.child_pid;
                        END IF;
                    EXCEPTION WHEN OTHERS THEN NULL; END;
                END;
                COMMIT;
            END LOOP;

            -- B. Timeout Guardián a Nivel de Proceso OS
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
                           CASE WHEN v_phase = 'SQL_DISCOVERY' THEN 1 ELSE 0 END, 0,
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
                COMMIT;
            END LOOP;

            SELECT pg_catalog.count(*) INTO v_active_workers FROM fdw.job_tasks WHERE job_id = v_job_id AND task_phase = v_phase AND status = 'RUNNING';
            SELECT pg_catalog.count(*) INTO v_pending_tasks  FROM fdw.job_tasks WHERE job_id = v_job_id AND task_phase = v_phase AND status = 'PENDING';

            EXIT WHEN (v_active_workers = 0 AND v_pending_tasks = 0);

            -- C. Despachador Paralelo (Sentencia única CALL para permitir COMMIT interno en top-level)
            WHILE v_active_workers < v_eff_max_workers AND v_pending_tasks > 0 LOOP
                SELECT t.task_id, t.id_server, pg_catalog.host(t.ip_server), t.port, t.target_db_name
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
                COMMIT;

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
                COMMIT;

                v_task_id := NULL;
            END LOOP;

            PERFORM pg_catalog.pg_sleep(0.25);
        END LOOP;
    END LOOP;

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


-- =========================================================================================
-- 6. ORQUESTADOR 2: RECOLECCIÓN AGENDADA MULTI-HILO (fdw.sp_orchestrate_remote_tasks)
-- =========================================================================================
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
    v_def_proc_timeout_sec  INT;
    v_eff_max_workers       INT;
    v_max_worker_processes  INT;

    v_vault_key             TEXT;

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
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    -- 0. Pre-Flight Checks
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

    PERFORM fdw.pgp_sym_decrypt(auth_password, v_vault_key)
    FROM fdw.cat_logins
    WHERE is_active = TRUE
    LIMIT 1;

    -- Propagar llave en GUC de sesión padre para que pg_background la herede en sentencia única CALL
    PERFORM pg_catalog.set_config('fdw.vault_key', v_vault_key, false);

    -- 1. Self-Healing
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

    -- 2. Crear Cabecera Maestra
    v_execution_params := pg_catalog.jsonb_build_object(
        'run_date',               p_run_date,
        'schedule_code',          p_schedule_code,
        'server_ids_filter',      p_server_ids,
        'environment_filter',     p_environment,
        'max_workers',            v_eff_max_workers,
        'default_srv_workers',    v_def_srv_workers,
        'hard_cap_srv_workers',   v_hard_cap_srv_workers,
        'default_proc_timeout',   v_def_proc_timeout_sec,
        'require_healthy',        p_require_healthy,
        'cutoff_time',            p_cutoff_time,
        'kill_active_on_cutoff',  p_kill_active_on_cutoff,
        'pg_background_version',  v_ext_version,
        'pg_background_schema',   v_ext_schema
    );

    INSERT INTO fdw.jobs (
        job_type, run_date, schedule_filter, orchestrator_pid, execution_params, status
    ) VALUES (
        CASE WHEN p_schedule_code IS NOT NULL THEN 'SCHEDULE_' || pg_catalog.upper(p_schedule_code) ELSE 'FULL_AUTO_PIPELINE' END,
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
            p_run_date, COALESCE(p_schedule_code, 'AUTO (ALL DUE)'), v_eff_max_workers,
            v_def_srv_workers, v_hard_cap_srv_workers, v_def_proc_timeout_sec;
        RAISE INFO '=========================================================================';
    END IF;

    -- 3. Poblar Cola de Recolección Agendada desde fn_get_scheduled_queries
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
        p_require_healthy => p_require_healthy
    ) sq
    ORDER BY sq.priority ASC, sq.id_server ASC, sq.id_query ASC, sq.target_db_name ASC;

    GET DIAGNOSTICS v_total_tasks = ROW_COUNT;

    UPDATE fdw.jobs
    SET total_tasks = v_total_tasks
    WHERE job_id = v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '[COLLECTION] Encoladas % tareas agendadas para %...', v_total_tasks, p_run_date;
    END IF;

    -- 4. Bucle de Despacho, Timeout Guardián por Proceso OS y Cosecha Forense por task_id
    LOOP
        -- A. Cosechar workers terminados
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
                            r_finished.target_db_name, r_finished.query_name, COALESCE(v_log_err, 'Ver WARNING');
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
                        r_finished.task_id, r_finished.ip_server, r_finished.port, r_finished.query_name, SQLERRM;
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
            COMMIT;
        END LOOP;

        -- B. Timeout Guardián a Nivel de Proceso OS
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
            COMMIT;
        END LOOP;

        -- C. Control de Cutoff Time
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
                    COMMIT;
                END LOOP;
            END IF;
        END IF;

        SELECT pg_catalog.count(*) INTO v_active_workers
        FROM fdw.job_tasks
        WHERE job_id = v_job_id AND task_phase = 'COLLECTION' AND status = 'RUNNING';

        SELECT pg_catalog.count(*) INTO v_pending_tasks
        FROM fdw.job_tasks
        WHERE job_id = v_job_id AND task_phase = 'COLLECTION' AND status = 'PENDING';

        EXIT WHEN (v_active_workers = 0 AND v_pending_tasks = 0);

        -- D. Despachador Concurrente (Sentencia única CALL para permitir COMMIT interno por lote)
        WHILE v_active_workers < v_eff_max_workers AND v_pending_tasks > 0 LOOP
            IF p_cutoff_time IS NOT NULL AND (pg_catalog.clock_timestamp()::TIME) >= p_cutoff_time THEN
                EXIT;
            END IF;

            SELECT t.task_id, t.id_server, pg_catalog.host(t.ip_server), t.port,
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

            -- Sentencia única CALL heredando fdw.vault_key de la sesión padre
            v_worker_sql := pg_catalog.format(
                'CALL fdw.sp_execute_remote_query(%s, %s, %L, NULL, FALSE, %s);',
                v_srv_id, v_qry_id, v_target_db, v_task_id
            );

            UPDATE fdw.job_tasks
            SET status     = 'RUNNING',
                started_at = pg_catalog.clock_timestamp()
            WHERE task_id = v_task_id;
            COMMIT;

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
            COMMIT;

            v_task_id := NULL;
        END LOOP;

        PERFORM pg_catalog.pg_sleep(0.5);
    END LOOP;

    -- 5. Cierre y Limpieza
    IF v_is_v2 THEN
        BEGIN
            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach_all()', v_ext_schema);
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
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

REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_tcp_probe(INT, INT, BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_sql_discovery(INT, TEXT, BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_db_probe(INT, VARCHAR, INT, TEXT, BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON PROCEDURE fdw.sp_orchestrate_discovery(INT[], VARCHAR, INT, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN) FROM PUBLIC;
REVOKE EXECUTE ON PROCEDURE fdw.sp_orchestrate_remote_tasks(DATE, VARCHAR, INT[], VARCHAR, INT, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC;

COMMIT;