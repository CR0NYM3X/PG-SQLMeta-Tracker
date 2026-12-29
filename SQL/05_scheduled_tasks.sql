/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   MÓDULO : Motor de Calendarización y Filtrado Jerárquico Bidimensional (Server + Database)
   VERSIÓN: V2.1.0 (Grado Diamante - DDL Completo CREATE, Listas Blancas/Negras, Patrones & Health Cert)
========================================================================================= */

BEGIN;

-- =========================================================================================
-- 1. CATÁLOGO MAESTRO DE CICLOS DE EJECUCIÓN: fdw.cat_schedules
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_schedules (
    id_schedule     SERIAL PRIMARY KEY,
    schedule_code   VARCHAR(30)  UNIQUE NOT NULL, -- 'DAILY', 'WEEKLY', 'BIWEEKLY', 'MONTHLY', 'QUARTERLY', 'YEARLY', 'ON_DEMAND'
    schedule_name   VARCHAR(100) NOT NULL,
    day_of_week     SMALLINT     NULL CHECK (day_of_week BETWEEN 1 AND 7), -- ISO: 1 = Lunes ... 7 = Domingo
    days_of_month   SMALLINT[]   NULL,                                     -- Ej: '{1}' o '{1,15}' (NULL = Todos los días)
    months_of_year  SMALLINT[]   NULL,                                     -- Ej: '{1,4,7,10}' (NULL = Todos los meses)
    is_automatic    BOOLEAN      NOT NULL DEFAULT TRUE,                    -- FALSE = Solo invocación manual ('ON_DEMAND')
    description     TEXT,
    is_active       BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp()
);

COMMENT ON TABLE fdw.cat_schedules 
IS 'Catálogo maestro de reglas matemáticas de disparo por calendario.';

INSERT INTO fdw.cat_schedules (
    schedule_code, schedule_name, day_of_week, days_of_month, months_of_year, is_automatic, description
) VALUES
    ('DAILY',     'Ejecución Diaria',             NULL, NULL,         NULL,              TRUE,  'Dispara todos los días del año.'),
    ('WEEKLY',    'Ejecución Semanal (Domingo)',  7,    NULL,         NULL,              TRUE,  'Dispara una vez por semana cada domingo (ISODOW = 7).'),
    ('BIWEEKLY',  'Ejecución Quincenal (1 y 15)', NULL, ARRAY[1,15],  NULL,              TRUE,  'Dispara los días 1 y 15 de cada mes.'),
    ('MONTHLY',   'Ejecución Mensual (Día 1)',    NULL, ARRAY[1],     NULL,              TRUE,  'Dispara el día 1 de cada mes.'),
    ('QUARTERLY', 'Ejecución Trimestral',         NULL, ARRAY[1],     ARRAY[1,4,7,10],   TRUE,  'Dispara el día 1 de Enero, Abril, Julio y Octubre.'),
    ('YEARLY',    'Ejecución Anual (1 Enero)',    NULL, ARRAY[1],     ARRAY[1],          TRUE,  'Dispara una vez al año el 1 de Enero.'),
    ('ON_DEMAND', 'Bajo Demanda (Manual)',        NULL, NULL,         NULL,              FALSE, 'Excluida del disparo automático; solo ejecución manual.')
ON CONFLICT (schedule_code) DO UPDATE
SET schedule_name  = EXCLUDED.schedule_name,
    day_of_week    = EXCLUDED.day_of_week,
    days_of_month  = EXCLUDED.days_of_month,
    months_of_year = EXCLUDED.months_of_year,
    is_automatic   = EXCLUDED.is_automatic,
    description    = EXCLUDED.description,
    is_active      = TRUE;


-- =========================================================================================
-- 2. REGLAS DE AGENDA Y ALCANCE GRANULAR: fdw.cat_query_schedules
-- =========================================================================================

CREATE TABLE IF NOT EXISTS fdw.cat_query_schedules (
    id_query_schedule SERIAL PRIMARY KEY,
    id_query          INT          NOT NULL REFERENCES fdw.cat_queries(id_query)     ON DELETE RESTRICT,
    id_schedule       INT          NOT NULL REFERENCES fdw.cat_schedules(id_schedule) ON DELETE RESTRICT,
    rule_type         VARCHAR(10)  NOT NULL DEFAULT 'INCLUDE' CHECK (rule_type IN ('INCLUDE', 'EXCLUDE')),
    environment       VARCHAR(20)  NULL,                                             -- NULL = Todos | Ej: 'PROD', 'QA', 'LAB'
    id_server         INT          NULL     REFERENCES fdw.cat_servers(id_server)     ON DELETE RESTRICT, -- NULL = Todos los servidores
    db_name           VARCHAR(255) NULL,                                             -- NULL = Todas las BDs | Ej: 'pruebas_db'
    db_pattern        VARCHAR(255) NULL,                                             -- NULL = Sin patrón | Ej: '%_copia', 'temp_%' (ILIKE)
    priority          INT          NOT NULL DEFAULT 100 CHECK (priority > 0),        -- Menor número = Mayor prioridad de despacho
    description       TEXT,
    is_active         BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),

    -- Integridad de reglas: no mezclar db_name exacto y db_pattern en la misma fila
    CONSTRAINT chk_qs_db_target_exclusive
        CHECK (NOT (NULLIF(trim(db_name), '') IS NOT NULL AND NULLIF(trim(db_pattern), '') IS NOT NULL)),

    -- Una regla EXCLUDE debe acotar al menos un criterio (ambiente, servidor, BD exacta o patrón de BD)
    CONSTRAINT chk_qs_exclude_requires_scope
        CHECK (
            rule_type <> 'EXCLUDE'
            OR NULLIF(trim(environment), '') IS NOT NULL
            OR id_server IS NOT NULL
            OR NULLIF(trim(db_name), '') IS NOT NULL
            OR NULLIF(trim(db_pattern), '') IS NOT NULL
        )
);

-- Índice único funcional que impide reglas duplicadas incluso cuando hay columnas NULL
CREATE UNIQUE INDEX IF NOT EXISTS uq_cat_query_schedules_rule_signature
ON fdw.cat_query_schedules (
    id_query,
    id_schedule,
    rule_type,
    COALESCE(upper(trim(environment)), '*'),
    COALESCE(id_server, -1),
    COALESCE(lower(trim(db_name)), '*'),
    COALESCE(lower(trim(db_pattern)), '*')
);

CREATE INDEX IF NOT EXISTS idx_cat_query_schedules_active_lookup
ON fdw.cat_query_schedules (id_query, id_schedule, rule_type, id_server)
WHERE is_active = TRUE;

COMMENT ON TABLE fdw.cat_query_schedules 
IS 'Matriz jerárquica de agenda y alcance (INCLUDE/EXCLUDE) por Ambiente, Servidor, Base de Datos exacta y Patrón ILIKE.';


-- =========================================================================================
-- 3. VISTA DE AUDITORÍA LEGIBLE DE REGLAS CONFIGURADAS: fdw.vw_query_schedules
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_query_schedules AS
SELECT qs.id_query_schedule,
       d.name                       AS dbms_name,
       q.id_query,
       q.query_name,
       q.lvl_exec,
       t.target_schema,
       t.target_table,
       sc.schedule_code,
       qs.rule_type,
       COALESCE(qs.environment, 'ALL_ENVS')                        AS scope_environment,
       COALESCE(s.ip_server::TEXT || ':' || s.port, 'ALL_SERVERS') AS scope_server,
       COALESCE(qs.db_name, qs.db_pattern, 'ALL_DATABASES')        AS scope_database,
       qs.priority,
       qs.is_active,
       qs.description
FROM fdw.cat_query_schedules qs
JOIN fdw.cat_queries q       ON q.id_query        = qs.id_query
JOIN fdw.cat_dbms d          ON d.id_dbms         = q.id_dbms
JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
JOIN fdw.cat_schedules sc    ON sc.id_schedule    = qs.id_schedule
LEFT JOIN fdw.cat_servers s  ON s.id_server       = qs.id_server;



/* =========================================================================================
   NOMBRE      : fdw.fn_get_scheduled_queries
   ¿QUÉ HACE?  : Calcula y retorna la lista exacta de consultas que deben ejecutarse hoy (o en una fecha
                 específica), permitiendo filtrar simultáneamente por servidores (p_server_ids) y por
                 consultas puntuales (p_query_ids).
   ¿QUÉ RETORNA?:
                 Retorna una TABLA (conjunto de filas) con 16 columnas que detallan cada tarea a
                 ejecutar:
                 - id_server (INT): ID del servidor en fdw.cat_servers.
                 - ip_server (VARCHAR(255)): Dirección IP o nombre de dominio (DNS) del servidor remoto.
                 - port (INT): Puerto de conexión del servidor remoto.
                 - environment (VARCHAR): Ambiente operativo (ej. PROD, QA, LAB).
                 - dbms_name (VARCHAR): Nombre del motor en fdw.cat_dbms.
                 - id_query (INT): ID de la consulta en fdw.cat_queries.
                 - query_name (VARCHAR): Nombre técnico de la consulta.
                 - lvl_exec (VARCHAR): Nivel de ejecución (SERVER o DATABASE).
                 - target_db_name (VARCHAR): Base de datos destino donde se ejecutará la consulta.
                 - target_schema (VARCHAR): Esquema local de ingesta.
                 - target_table (VARCHAR): Tabla local de ingesta.
                 - schedule_code (VARCHAR): Ciclo de agenda activado (o AD_HOC si se invocó por p_query_ids sin ciclo).
                 - priority (INT): Prioridad numérica de despacho (menor = mayor prioridad).
                 - fetch_batch_size (INT): Tamaño de lote de extracción (0 = directo).
                 - fetch_delay_ms (INT): Pausa en milisegundos entre lotes.
                 - process_timeout_sec (INT): Timeout guardián a nivel de proceso OS.
   FUNCIONAMIENTO:
                 Revisa el calendario (diario, semanal, mensual, etc.), filtra servidores activos con
                 driver instalado y habilitado, verifica compatibilidad de versión mediante el driver
                 enrutado por dbms_code y aplica las reglas de inclusión/exclusión (INCLUDE / EXCLUDE)
                 o disparo ad-hoc por p_query_ids sin duplicar tareas.
   PARÁMETROS  :
   - p_run_date (DATE | Default: CURRENT_DATE):
       Fecha de referencia para evaluar el calendario y los chequeos de salud del día.
   - p_schedule_code (VARCHAR | Default: NULL):
       Permite filtrar o forzar un ciclo específico de ejecución. NULL evalúa todos los ciclos
       automáticos que corresponden a p_run_date.
   - p_server_ids (INT[] | Default: NULL):
       Filtra los servidores donde se va a ejecutar. NULL incluye todos los servidores activos.
   - p_environment (VARCHAR | Default: NULL):
       Filtra por ambiente (ej. 'PROD', 'QA', 'LAB'). NULL incluye todos los ambientes.
   - p_require_healthy (BOOLEAN | Default: TRUE):
       TRUE exige certificación de salud del día (Discovery) | FALSE omite revisión de salud.
   - p_query_ids (INT[] | Default: NULL):
       Filtra qué consultas específicas deben ejecutarse. NULL evalúa todas las elegibles.
========================================================================================= */
DROP FUNCTION IF EXISTS fdw.fn_get_scheduled_queries(DATE, VARCHAR, INT[], VARCHAR, BOOLEAN, INT[]);

CREATE OR REPLACE FUNCTION fdw.fn_get_scheduled_queries(
    p_run_date          DATE    DEFAULT CURRENT_DATE,
    p_schedule_code     VARCHAR DEFAULT NULL,  -- NULL = Todos los ciclos que tocan en p_run_date | Ej: 'MONTHLY' = Solo ese ciclo
    p_server_ids        INT[]   DEFAULT NULL,  -- NULL = Todos los servidores activos | O arreglo de IDs puntuales
    p_environment       VARCHAR DEFAULT NULL,  -- NULL = Todos los ambientes | Ej: 'PROD'
    p_require_healthy   BOOLEAN DEFAULT TRUE,  -- TRUE = Filtra solo servidores (tcp_ok=1, sql_ok=1) y BDs (is_reachable=1 si discovery_enable_db_probe=true) | FALSE = Fallback al último inventario conocido en cat_databases
    p_query_ids         INT[]   DEFAULT NULL   -- NULL = Todas las queries elegibles | O arreglo de IDs puntuales de consulta
)
RETURNS TABLE(
    id_server           INT,
    ip_server           VARCHAR(255),
    port                INT,
    environment         VARCHAR,
    dbms_name           VARCHAR,
    id_query            INT,
    query_name          VARCHAR,
    lvl_exec            VARCHAR,
    target_db_name      VARCHAR,
    target_schema       VARCHAR,
    target_table        VARCHAR,
    schedule_code       VARCHAR,
    priority            INT,
    fetch_batch_size    INT,
    fetch_delay_ms      INT,
    process_timeout_sec INT
)
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    v_dom              SMALLINT := EXTRACT(DAY FROM p_run_date)::SMALLINT;
    v_month            SMALLINT := EXTRACT(MONTH FROM p_run_date)::SMALLINT;
    v_isodow           SMALLINT := EXTRACT(ISODOW FROM p_run_date)::SMALLINT;
    v_sched_filt       VARCHAR  := NULLIF(upper(trim(p_schedule_code)), '');
    v_env_filt         VARCHAR  := NULLIF(upper(trim(p_environment)), '');
    v_db_probe_enabled BOOLEAN  := COALESCE((SELECT value::BOOLEAN FROM fdw.config WHERE name = 'discovery_enable_db_probe'), TRUE);
BEGIN
    RETURN QUERY
    WITH active_schedules AS (
        -- 1. Determinar qué ciclos (id_schedule) disparan en p_run_date (o todos si se filtran p_query_ids explícitos sin ciclo)
        SELECT sc.id_schedule,
               sc.schedule_code
        FROM fdw.cat_schedules sc
        WHERE sc.is_active = TRUE
          AND (
              (v_sched_filt IS NOT NULL AND upper(sc.schedule_code) = v_sched_filt)
              OR
              (v_sched_filt IS NULL AND p_query_ids IS NOT NULL)
              OR
              (
                  v_sched_filt IS NULL
                  AND p_query_ids IS NULL
                  AND sc.is_automatic = TRUE
                  AND (sc.day_of_week    IS NULL OR v_isodow = sc.day_of_week)
                  AND (sc.days_of_month  IS NULL OR v_dom    = ANY(sc.days_of_month))
                  AND (sc.months_of_year IS NULL OR v_month  = ANY(sc.months_of_year))
              )
          )
    ),
    eligible_servers AS (
        -- 2. Resolver una sola vez por servidor su salud diaria, default_db (servidor -> cat_dbms) y su versión normalizada (BIGINT)
        SELECT s.id_server,
               s.id_dbms,
               s.ip_server,
               s.port,
               COALESCE(
                   NULLIF(trim(s.default_db), ''),
                   NULLIF(trim(d.default_db), ''),
                   'postgres'
               )                                                                 AS eff_default_db,
               COALESCE(NULLIF(upper(trim(s.environment)), ''), 'PROD')::VARCHAR AS environment,
               d.name::VARCHAR                                                   AS dbms_name,
               ver.rdbms_code,
               fdw.fn_convert_versions(ver.rdbms_code, ver.eff_version_raw)      AS eff_version_big
        FROM fdw.cat_servers s
        JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
        CROSS JOIN LATERAL (
            SELECT COALESCE(NULLIF(lower(trim(d.dbms_code)), ''), lower(trim(d.name))) AS rdbms_code,
                   COALESCE(
                       (SELECT substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)')
                        FROM fdw.cat_versions v
                        WHERE v.ip_server   = s.ip_server
                          AND v.port        = s.port
                          AND v.date_insert <  (p_run_date + INTERVAL '1 day')
                          AND (NOT (p_require_healthy AND v_db_probe_enabled) OR v.date_insert >= p_run_date)
                        ORDER BY v.date_insert DESC
                        LIMIT 1),
                       NULLIF(substring(s.server_version FROM '([0-9]+(?:\.[0-9]+)*)'), ''),
                       NULLIF(trim(d.fallback_version), ''),
                       '1.0'
                   ) AS eff_version_raw
        ) ver
        LEFT JOIN LATERAL (
            SELECT sh.tcp_ok, sh.sql_ok
            FROM fdw.cat_server_health sh
            WHERE sh.id_server    = s.id_server
              AND sh.date_insert >= p_run_date
              AND sh.date_insert <  (p_run_date + INTERVAL '1 day')
            ORDER BY sh.date_insert DESC
            LIMIT 1
        ) srv_h ON p_require_healthy
        WHERE s.is_active           = TRUE
          AND d.is_supported        = TRUE
          AND d.is_driver_installed = TRUE
          AND (p_server_ids IS NULL OR s.id_server = ANY(p_server_ids))
          AND (v_env_filt   IS NULL OR upper(COALESCE(s.environment, 'PROD')) = v_env_filt)
          AND (NOT p_require_healthy OR (COALESCE(srv_h.tcp_ok, 0) = 1 AND COALESCE(srv_h.sql_ok, 0) = 1))
    ),
    candidate_targets AS (
        -- 3. Expandir el universo físico válido filtrado opcionalmente por p_query_ids
        SELECT es.id_server,
               es.ip_server,
               es.port,
               es.environment,
               es.dbms_name,
               q.id_query,
               q.query_name,
               q.lvl_exec,
               CASE
                   WHEN q.lvl_exec = 'SERVER' THEN es.eff_default_db
                   ELSE db.db_name
               END::VARCHAR                                                      AS target_db_name,
               t.target_schema,
               t.target_table,
               q.fetch_batch_size,
               q.fetch_delay_ms,
               q.process_timeout_sec
        FROM eligible_servers es
        JOIN fdw.cat_queries q       ON q.id_dbms         = es.id_dbms
        JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
        LEFT JOIN LATERAL (
            SELECT DISTINCT ON (lower(cdb.db_name)) cdb.db_name
            FROM fdw.cat_databases cdb
            WHERE q.lvl_exec      = 'DATABASE'
              AND cdb.ip_server   = es.ip_server
              AND cdb.port        = es.port
              AND cdb.status      = 1
              AND cdb.date_insert <  (p_run_date + INTERVAL '1 day')
              AND (
                  (
                      p_require_healthy
                      AND v_db_probe_enabled
                      AND cdb.date_insert >= p_run_date
                      AND COALESCE((
                          SELECT dbh.is_reachable
                          FROM fdw.cat_db_health dbh
                          WHERE dbh.ip_server      = cdb.ip_server
                            AND dbh.port           = cdb.port
                            AND lower(dbh.db_name) = lower(cdb.db_name)
                            AND dbh.date_insert   >= p_run_date
                            AND dbh.date_insert   <  (p_run_date + INTERVAL '1 day')
                          ORDER BY dbh.date_insert DESC
                          LIMIT 1
                      ), 0) = 1
                  )
                  OR
                  (
                      (NOT p_require_healthy OR NOT v_db_probe_enabled)
                      AND cdb.date_insert >= (
                          SELECT date_trunc('day', MAX(cdb_last.date_insert))
                          FROM fdw.cat_databases cdb_last
                          WHERE cdb_last.ip_server   = es.ip_server
                            AND cdb_last.port        = es.port
                            AND cdb_last.date_insert < (p_run_date + INTERVAL '1 day')
                      )
                  )
              )
            ORDER BY lower(cdb.db_name), cdb.date_insert DESC
        ) db ON (q.lvl_exec = 'DATABASE')
        WHERE q.is_active = TRUE
          AND t.is_active = TRUE
          AND (p_query_ids IS NULL OR q.id_query = ANY(p_query_ids))
          AND (q.lvl_exec = 'SERVER' OR db.db_name IS NOT NULL)
          AND (
              q.query_name IN ('cat_versions', 'cat_databases')
              OR (
                  es.eff_version_big >= fdw.fn_convert_versions(es.rdbms_code, q.min_version)
                  AND es.eff_version_big <= fdw.fn_convert_versions(es.rdbms_code, q.max_version)
              )
          )
    ),
    evaluated_rules AS (
        -- 4. Evaluar reglas de precedencia INCLUDE/EXCLUDE (soporta ejecución ad-hoc cuando se pasa p_query_ids sin INCLUDE previo)
        SELECT ct.*,
               COALESCE(asch.schedule_code, 'AD_HOC'::VARCHAR) AS schedule_code,
               COALESCE(inc.priority, 100)                     AS priority,
               COALESCE(inc.specificity_score, 0)              AS specificity_score
        FROM candidate_targets ct
        LEFT JOIN active_schedules asch ON TRUE
        LEFT JOIN LATERAL (
            SELECT qs.priority,
                   (
                       (CASE WHEN qs.id_server IS NOT NULL THEN 100 ELSE 0 END) +
                       (CASE WHEN qs.environment IS NOT NULL THEN 20 ELSE 0 END) +
                       (CASE WHEN qs.db_name IS NOT NULL THEN 50
                             WHEN qs.db_pattern IS NOT NULL THEN 25
                             ELSE 0 END)
                   ) AS specificity_score
            FROM fdw.cat_query_schedules qs
            WHERE qs.id_query    = ct.id_query
              AND qs.id_schedule = asch.id_schedule
              AND qs.rule_type   = 'INCLUDE'
              AND qs.is_active   = TRUE
              AND (qs.environment IS NULL OR upper(trim(qs.environment)) = ct.environment)
              AND (qs.id_server   IS NULL OR qs.id_server = ct.id_server)
              AND (
                  ct.lvl_exec = 'SERVER'
                  OR (qs.db_name IS NULL AND qs.db_pattern IS NULL)
                  OR (qs.db_name IS NOT NULL AND lower(trim(qs.db_name)) = lower(ct.target_db_name))
                  OR (qs.db_pattern IS NOT NULL AND ct.target_db_name ILIKE trim(qs.db_pattern))
              )
            ORDER BY specificity_score DESC, qs.priority ASC
            LIMIT 1
        ) inc ON TRUE
        WHERE (
            inc.priority IS NOT NULL
            OR (
                p_query_ids IS NOT NULL
                AND v_sched_filt IS NULL
                AND NOT EXISTS (
                    SELECT 1 FROM fdw.cat_query_schedules any_inc
                    WHERE any_inc.id_query  = ct.id_query
                      AND any_inc.rule_type = 'INCLUDE'
                      AND any_inc.is_active = TRUE
                )
            )
        )
        AND NOT EXISTS (
            SELECT 1
            FROM fdw.cat_query_schedules ex
            WHERE ex.id_query    = ct.id_query
              AND (asch.id_schedule IS NULL OR ex.id_schedule = asch.id_schedule)
              AND ex.rule_type   = 'EXCLUDE'
              AND ex.is_active   = TRUE
              AND (ex.environment IS NULL OR upper(trim(ex.environment)) = ct.environment)
              AND (ex.id_server   IS NULL OR ex.id_server = ct.id_server)
              AND (
                  (ex.db_name IS NULL AND ex.db_pattern IS NULL)
                  OR (ex.db_name IS NOT NULL AND lower(trim(ex.db_name)) = lower(ct.target_db_name))
                  OR (ex.db_pattern IS NOT NULL AND ct.target_db_name ILIKE trim(ex.db_pattern))
              )
              AND (
                  (CASE WHEN ex.id_server IS NOT NULL THEN 100 ELSE 0 END) +
                  (CASE WHEN ex.environment IS NOT NULL THEN 20 ELSE 0 END) +
                  (CASE WHEN ex.db_name IS NOT NULL THEN 50
                        WHEN ex.db_pattern IS NOT NULL THEN 25
                        ELSE 0 END)
              ) >= COALESCE(inc.specificity_score, 0)
        )
    )
    -- 5. Deduplicar si múltiples ciclos activan la misma query sobre el mismo target
    SELECT DISTINCT ON (er.id_server, er.id_query, er.target_db_name)
           er.id_server,
           er.ip_server,
           er.port,
           er.environment,
           er.dbms_name,
           er.id_query,
           er.query_name,
           er.lvl_exec,
           er.target_db_name,
           er.target_schema,
           er.target_table,
           er.schedule_code,
           er.priority,
           er.fetch_batch_size,
           er.fetch_delay_ms,
           er.process_timeout_sec
    FROM evaluated_rules er
    ORDER BY er.id_server ASC,
             er.id_query ASC,
             er.target_db_name ASC,
             er.specificity_score DESC,
             er.priority ASC;

EXCEPTION
    WHEN QUERY_CANCELED THEN
        RAISE EXCEPTION 'CANCELED [GET_SCHEDULED_QUERIES]: Consulta de agenda cancelada.';
    WHEN OTHERS THEN
        RAISE EXCEPTION 'ERROR [GET_SCHEDULED_QUERIES]: %', SQLERRM;
END;
$$;

-- Blindaje Zero-Trust (Diego & Valeria)
REVOKE EXECUTE ON FUNCTION fdw.fn_get_scheduled_queries(DATE, VARCHAR, INT[], VARCHAR, BOOLEAN, INT[]) FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_get_scheduled_queries(DATE, VARCHAR, INT[], VARCHAR, BOOLEAN, INT[]) IS
'¿QUÉ HACE?: Calcula y retorna la lista exacta de consultas que deben ejecutarse en una fecha, permitiendo filtrar por servidores y por consultas específicas.
¿QUÉ RETORNA?: Retorna una TABLA con 16 columnas por cada tarea programada (id_server, ip_server VARCHAR(255), port, environment, dbms_name, id_query, query_name, lvl_exec, target_db_name, target_schema, target_table, schedule_code, priority, fetch_batch_size, fetch_delay_ms, process_timeout_sec).
FUNCIONAMIENTO: Revisa el calendario, filtra servidores con driver certificado y habilitado, valida compatibilidad de versión y aplica reglas INCLUDE/EXCLUDE con soporte de filtros p_server_ids y p_query_ids.
PARÁMETROS:
- p_run_date (DATE, default CURRENT_DATE): Fecha de referencia para evaluar el calendario y la salud del día.
- p_schedule_code (VARCHAR, default NULL): NULL = Todos los ciclos que tocan | Valor (ej. MONTHLY, ON_DEMAND) = Fuerza solo ese ciclo.
- p_server_ids (INT[], default NULL): NULL = Todos los servidores activos | Arreglo INT[] = Solo los IDs de servidor indicados.
- p_environment (VARCHAR, default NULL): NULL = Todos los ambientes | Ej. PROD, QA, LAB.
- p_require_healthy (BOOLEAN, default TRUE): TRUE = Exige salud certificada hoy | FALSE = Fallback al último inventario conocido en cat_databases.
- p_query_ids (INT[], default NULL): NULL = Todas las queries elegibles | Arreglo INT[] = Solo las consultas indicadas.';


COMMIT;


