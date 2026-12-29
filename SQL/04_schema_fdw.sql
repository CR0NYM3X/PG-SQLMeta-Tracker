/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   MÓDULO: Motor de Generación Dinámica dblink basado en Metadatos (Esquema fdw)
   VERSIÓN: V1.1.0 (Grado Diamante - Zero-Trust Vault, Normalized Columns, TCP/Health & Process Timeout)

========================================================================================= */

/*
\c postgres
drop database db_test;
create database db_test;
\c db_test
*/

BEGIN;

CREATE SCHEMA IF NOT EXISTS fdw;
CREATE SCHEMA IF NOT EXISTS psql;
CREATE SCHEMA IF NOT EXISTS mssql;
CREATE SCHEMA IF NOT EXISTS mysql;

CREATE EXTENSION IF NOT EXISTS dblink        WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS tds_fdw       WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS mysql_fdw     WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS pgcrypto      WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS pg_background WITH SCHEMA fdw;




-- =========================================================================================
-- [DOMINIO 2]: TOPOLOGÍA Y RADAR
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_dbms (
    id_dbms            SERIAL PRIMARY KEY,
    name               VARCHAR(50)  UNIQUE NOT NULL,
    dbms_code          VARCHAR(20)  UNIQUE NOT NULL CHECK (dbms_code ~ '^[A-Za-z0-9_]+$'),
    default_port       INT          NOT NULL DEFAULT 5432 CHECK (default_port BETWEEN 1 AND 65535),
    default_db         VARCHAR(100) NOT NULL DEFAULT 'postgres',
    fallback_version   VARCHAR(50)  NOT NULL DEFAULT '1.0' CHECK (fallback_version ~ '^[0-9]+(\.[0-9]+)*$'),
    is_driver_installed BOOLEAN     NOT NULL DEFAULT FALSE,
    driver_verified_at TIMESTAMPTZ  NULL,
    is_supported       BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at         TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp()
);

COMMENT ON COLUMN fdw.cat_dbms.is_driver_installed IS 'TRUE = Certificación técnica automática de que fn_driver_<code>_version, sp_driver_<code>_exec y sp_driver_<code>_probe existen en fdw y están compilados en los despachadores.';
COMMENT ON COLUMN fdw.cat_dbms.driver_verified_at IS 'Marca de tiempo de la última certificación exitosa del contrato del driver.';
COMMENT ON COLUMN fdw.cat_dbms.is_supported IS 'Interruptor operativo del administrador: TRUE = Habilitado para operar | FALSE = Deshabilitado temporalmente.';



INSERT INTO fdw.cat_dbms (
    name, dbms_code, default_port, default_db, fallback_version, is_supported
) VALUES
    ('POSTGRESQL', 'PSQL',   5432, 'postgres',           '10.0', FALSE),
    ('SQLSERVER',  'MSSQL',  1433, 'master',             '15.0', FALSE),
    ('MYSQL',      'MYSQL',  3306, 'information_schema', '8.0',  FALSE),
    ('ORACLE',     'ORACLE', 1521, 'ORCL',               '19.0', FALSE)
ON CONFLICT (name) DO UPDATE
SET dbms_code        = EXCLUDED.dbms_code,
    default_port     = EXCLUDED.default_port,
    default_db       = EXCLUDED.default_db,
    fallback_version = EXCLUDED.fallback_version,
    is_supported     = EXCLUDED.is_supported;

CREATE UNIQUE INDEX IF NOT EXISTS uq_cat_dbms_code ON fdw.cat_dbms (lower(dbms_code));


-- =========================================================================================
-- [DOMINIO 3]: BÓVEDA CERO-CONFIANZA (Credenciales)
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_logins (
    id_credential SERIAL PRIMARY KEY,
    auth_user     VARCHAR(100) NOT NULL,
    auth_password BYTEA NOT NULL, -- Cifrado con pgp_sym_encrypt(password, key, 'cipher-algo=aes256')
    description TEXT,
    is_active     BOOLEAN NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);



CREATE TABLE IF NOT EXISTS fdw.cat_servers (
    id_server      SERIAL PRIMARY KEY,
    id_dbms        INT NOT NULL REFERENCES fdw.cat_dbms(id_dbms) ON DELETE RESTRICT,
    id_credential  INT NOT NULL REFERENCES fdw.cat_logins(id_credential) ON DELETE RESTRICT,
    ip_server      VARCHAR(255) NOT NULL CHECK (
        ip_server ~ '^[a-zA-Z0-9]([a-zA-Z0-9\-\.:]{0,253}[a-zA-Z0-9])?$'
        AND ip_server !~ '[;''"\\$\(`\|&><[:space:]]'
    ),
    port           INT NOT NULL CHECK (port BETWEEN 1 AND 65535),
    default_db     VARCHAR(100),
    server_version VARCHAR(50) CHECK (server_version IS NULL OR server_version ~ '^[0-9]+(\.[0-9]+)*$'),
    environment    VARCHAR(20) DEFAULT 'PROD',
    custom_params  JSONB DEFAULT '{}'::jsonb,  --- puedes configurar parametros como max_workers
    is_active      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (ip_server, port)
);

-- =========================================================================================
-- [DOMINIO 1]: CONFIGURACIÓN GLOBAL (Corregido y Homologado)
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.config (
    id_config   SERIAL PRIMARY KEY,
    name        VARCHAR(255) UNIQUE NOT NULL,
    value       VARCHAR(255) NOT NULL,
    unit        VARCHAR(50),
    description TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO fdw.config (name, value, unit, description) VALUES 
    ('default_connection_timeout',  '3',                 'seconds',  'Tiempo global para pruebas TCP/SQL si el servidor no tiene override.'),
    ('discovery_enable_tcp_check',  'true',              'boolean',  'Usa (true) en PostgreSQL con acceso al S.O, usa (pg_tcpcheck). Usar false en PaaS (Cloud SQL, RDS).'),
    ('discovery_enable_db_probe',   'true',              'boolean',  'Usa (true) para ejecutar SELECT 1 individual por cada BD descubierta. Usar false en escala masiva (+6,000 servidores) para confiar en status=1 de cat_databases.'),
    ('global_max_workers',          '80',                'workers',  'Tope absoluto de procesos pg_background en toda la instancia.'),
    ('default_workers_per_server',  '2',                 'workers',  'Hilos por defecto para servidores sin override en custom_params.'),
    ('hard_cap_workers_per_server', '10',                'workers',  'Techo de acero por servidor. Previene acaparamiento por mala configuración.'),
    ('application_name',            'SQLMeta Tracker',   'text',     'Identificador de aplicación enviado en el connection string de dblink.'),
    ('default_statement_timeout',   '1200000',           'ms',       'Timeout de ejecución por defecto en el servidor remoto (20 min).'),
    ('default_process_timeout_sec', '1200',              'seconds',  'Timeout guardián a nivel de proceso OS pg_background (1200s = 20 min, 0 = ilimitado).'),
    ('discovery_tcp_timeout_sec',   '2',                 'seconds',  'Timeout estricto para sonda TCP en descubrimiento.'),
    ('discovery_sql_timeout_sec',   '3',                 'seconds',  'Timeout estricto para sonda SQL (version/databases) en descubrimiento.'),
    ('discovery_db_timeout_sec',    '2',                 'seconds',  'Timeout estricto para prueba SELECT 1 por base de datos en descubrimiento.'),
    ('default_lock_timeout',        '5000',              'ms',       'Timeout de bloqueos por defecto en el servidor remoto (5 seg).'),
    ('default_client_encoding',     'utf8',              'text',     'Codificación de cliente inyectada en la sesión remota.'),
    ('default_sslmode',             'prefer',            'text',     'Modo SSL por defecto para conexiones libpq (prefer/require/verify-full).'),
    ('default_fetch_batch_size',    '5000',              'rows',     'Cantidad de filas por lote cuando una query usa cursor dblink_fetch.'),
    ('default_fetch_delay_ms',      '0',                 'ms',       'Pausa en milisegundos entre cada fetch para evitar saturar el servidor remoto (0 = sin pausa).'),
    ('max_fetch_delay_ms',          '5000',              'ms',       'Techo máximo permitido de pausa entre fetches (5 seg) para evitar sesiones colgadas.'),
    ('default_part_interval',       'MONTHLY',           'enum',     'Intervalo por defecto para tablas particionadas (HOURLY, DAILY, MONTHLY).'),
    ('default_retention_period',    '3 mons',            'interval', 'Periodo de retención por defecto antes de purgar particiones históricas.'),
    ('default_pre_create_amount',   '12',                'units',    'Cantidad de particiones futuras a pre-crear automáticamente.'),
    ('user_mapping_tds_fdw',        'postgres',          'role',     'Usuario local de PostgreSQL usado en CREATE USER MAPPING FOR <user> de tds_fdw.'),
    ('version',                     '3.0',               'text',     'Versión  del proyecto'),
    ('tds_version',                 '7.4',               'text',     'Versión del framework / protocolo TDS por defecto (ej. 7.4 para SQL Server).')  
ON CONFLICT (name) DO UPDATE 
SET value = EXCLUDED.value, updated_at = clock_timestamp();




-- =========================================================================================
-- [DOMINIO 2]: CATÁLOGO DE TABLAS Y COLUMNAS DESTINO (Reutilizable y Sin Borrado en Cascada)
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_target_tables (
    id_target_table      SERIAL PRIMARY KEY,
    target_schema        VARCHAR(100) NOT NULL,
    target_table         VARCHAR(100) NOT NULL,
    is_partitioned       BOOLEAN      NOT NULL DEFAULT FALSE,
    partition_column     VARCHAR(100) NOT NULL DEFAULT 'date_insert',
    keep_latest_snapshot BOOLEAN      NOT NULL DEFAULT FALSE,
    description          TEXT,
    is_active            BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at           TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (target_schema, target_table)
);
COMMENT ON TABLE fdw.cat_target_tables IS 'Catálogo maestro de tablas destino. Múltiples queries pueden apuntar a la misma tabla.';
COMMENT ON COLUMN fdw.cat_target_tables.is_partitioned IS 'TRUE = La tabla destino (o su his_* cuando keep_latest_snapshot=TRUE) se crea como PARTITION BY RANGE en prttb.';
COMMENT ON COLUMN fdw.cat_target_tables.partition_column IS 'Columna TIMESTAMPTZ clave de particionamiento (por defecto date_insert).';
COMMENT ON COLUMN fdw.cat_target_tables.keep_latest_snapshot IS 'TRUE = Crea automáticamente <schema>.his_<tabla> (particionada prttb) para ingesta y <schema>.<tabla> (LOGGED) para la última foto vigente.';



CREATE TABLE IF NOT EXISTS fdw.cat_target_columns (
    id_column       SERIAL PRIMARY KEY,
    id_target_table INT NOT NULL REFERENCES fdw.cat_target_tables(id_target_table) ON DELETE RESTRICT,
    column_order    SMALLINT NOT NULL CHECK (column_order > 0),
    column_name     VARCHAR(100) NOT NULL,
    data_type       VARCHAR(100) NOT NULL, -- Ej. 'INT', 'VARCHAR(255)'
    created_at      TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id_target_table, column_order),
    UNIQUE (id_target_table, column_name)
);

COMMENT ON TABLE fdw.cat_target_tables IS 'Catálogo maestro de tablas destino. Múltiples queries pueden apuntar a la misma tabla.';
COMMENT ON TABLE fdw.cat_target_columns IS 'Columnas y tipos para dblink/INSERT. Borrar una fila aquí no afecta a cat_queries ni a cat_target_tables.';


-- =========================================================================================
-- [DOMINIO 4]: DICCIONARIO DINÁMICO Y DEFINICIÓN DE COLUMNAS DE RETORNO
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_queries (
    id_query             SERIAL PRIMARY KEY,
    id_dbms              INT NOT NULL REFERENCES fdw.cat_dbms(id_dbms) ON DELETE RESTRICT,
    id_target_table      INT NOT NULL REFERENCES fdw.cat_target_tables(id_target_table) ON DELETE RESTRICT,
    query_name           VARCHAR(50) NOT NULL,
    query                TEXT NOT NULL,
    lvl_exec             VARCHAR(20) NOT NULL DEFAULT 'DATABASE' CHECK (lvl_exec IN ('SERVER', 'DATABASE')),
    fetch_batch_size     INT NOT NULL DEFAULT 0 CHECK (fetch_batch_size >= 0),
    fetch_delay_ms       INT NOT NULL DEFAULT 0 CHECK (fetch_delay_ms >= 0),
    pagination_column    VARCHAR(128) NULL,
    statement_timeout_ms INT NULL,
    lock_timeout_ms      INT NULL,
    process_timeout_sec  INT NULL CHECK (process_timeout_sec >= 0), -- 0 = Ilimitado | NULL = Hereda default_process_timeout_sec (1200s)
    min_version          VARCHAR(50) NOT NULL DEFAULT '0'   CHECK (min_version ~ '^[0-9]+(\.[0-9]+)*$'),
    max_version          VARCHAR(50) NOT NULL DEFAULT '999' CHECK (max_version ~ '^[0-9]+(\.[0-9]+)*$'),
    description          TEXT,
    is_active            BOOLEAN NOT NULL DEFAULT TRUE,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),

    CONSTRAINT uq_cat_queries_dbms_name_versions UNIQUE (id_dbms, query_name, min_version, max_version)
);

COMMENT ON COLUMN fdw.cat_queries.fetch_batch_size 
IS '0 = Ejecución directa en un solo paso. > 0 = Extracción por lotes de N filas con COMMIT por cada lote.';

COMMENT ON COLUMN fdw.cat_queries.fetch_delay_ms 
IS 'Tiempo de espera en milisegundos entre cada lote fetch para no saturar el servidor remoto (0 = sin pausa, hereda default_fetch_delay_ms).';

COMMENT ON COLUMN fdw.cat_queries.pagination_column 
IS 'Opcional para SQL Server (tds_fdw): Columna incremental (ej. id o OffsetArchivo) para paginación Keyset ultra-rápida; si es NULL usa OFFSET/FETCH automático.';

COMMENT ON COLUMN fdw.cat_queries.process_timeout_sec
IS 'Timeout guardián a nivel de proceso OS pg_background en segundos (0 = ilimitado, NULL = hereda default_process_timeout_sec en fdw.config).';


-- 3. Tabla Maestra Particionada fdw.log_exec_query (Particiones en prttb)
CREATE TABLE fdw.log_exec_query (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    task_id        BIGINT       NULL,                   -- Enlace forense directo a fdw.job_tasks.task_id (NULL si es ejecución manual)
    batch_group_id BIGINT       NULL,                   -- Agrupa todos los fetches (1..N) de una misma corrida
    fetch_seq      INT          NOT NULL DEFAULT 0,     -- 0 = Directo | 1..N = Número de iteración dblink_fetch
    is_last_fetch  BOOLEAN      NOT NULL DEFAULT TRUE,  -- TRUE en ejecución directa o en el último fetch del cursor
    id_server      INT          NOT NULL,
    id_query       INT          NOT NULL,
    db_name        VARCHAR(255) NOT NULL,
    status         VARCHAR(15)  NOT NULL CHECK (status IN ('OK', 'ERROR', 'CANCELED')),
    rows_affected  BIGINT       NOT NULL DEFAULT 0,
    error_msg      TEXT,                                -- NULL si status = 'OK'
    query_exec     TEXT,                                -- NULL si status = 'OK' | Poblado solo en fallo (masked)
    start_time     TIMESTAMPTZ  NOT NULL,
    date_insert    TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp()
) PARTITION BY RANGE (date_insert);

COMMENT ON TABLE fdw.log_exec_query IS 'Bitácora interna particionada con trazabilidad granular por lote fetch (Maestra en fdw, particiones en prttb).';
COMMENT ON COLUMN fdw.log_exec_query.task_id IS 'Identificador único de tarea del orquestador (fdw.job_tasks.task_id); NULL cuando se invoca manualmente en terminal.';
COMMENT ON COLUMN fdw.log_exec_query.batch_group_id IS 'ID único de corrida que agrupa todos los lotes fetch (1..N) de un mismo cursor.';
COMMENT ON COLUMN fdw.log_exec_query.fetch_seq IS '0 = Ejecución directa (Single-Shot). >= 1 = Número secuencial de lote dblink_fetch.';
COMMENT ON COLUMN fdw.log_exec_query.is_last_fetch IS 'Indica si este registro corresponde al cierre/último lote del cursor.';

-- 4. Índices optimizados para auditoría general y rastreo de corridas por cursor
CREATE INDEX idx_log_exec_query_srv_qry_date
ON fdw.log_exec_query (id_server, id_query, date_insert DESC);

CREATE INDEX idx_log_exec_query_task_id
ON fdw.log_exec_query (task_id, id DESC)
WHERE task_id IS NOT NULL;

CREATE INDEX idx_log_exec_query_batch_group
ON fdw.log_exec_query (batch_group_id, fetch_seq)
WHERE batch_group_id IS NOT NULL;

CREATE INDEX idx_log_exec_query_failures
ON fdw.log_exec_query (status, date_insert DESC)
WHERE status <> 'OK';


-- 5. Registrar política en prttb y crear particiones
SELECT prttb.fn_register_partition_policy(
    p_target_schema     => 'fdw',
    p_target_table      => 'log_exec_query',
    p_part_interval     => COALESCE((SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'), 'MONTHLY'::prttb.partition_interval),
    p_retention_period  => COALESCE((SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'), '3 mons'::INTERVAL),
    p_pre_create_amount => COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'), 12)
);

SELECT prttb.fn_maintenance_partitions(TRUE);


-- =========================================================================================
-- [NUEVO]: TABLAS PARTICIONADAS DE SALUD Y ALCANCE (fdw.cat_server_health & fdw.cat_db_health)
-- =========================================================================================
CREATE TABLE fdw.cat_server_health (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    task_id        BIGINT        NULL,
    id_server      INT           NOT NULL,
    ip_server      VARCHAR(255)  NOT NULL,
    port           INT           NOT NULL,
    dbms_name      VARCHAR(50)   NOT NULL,
    tcp_ok         SMALLINT      NOT NULL DEFAULT 0 CHECK (tcp_ok IN (0, 1)),
    sql_ok         SMALLINT      NOT NULL DEFAULT 0 CHECK (sql_ok IN (0, 1)),
    tcp_latency_ms NUMERIC(10,2) NULL,
    sql_latency_ms NUMERIC(10,2) NULL,
    error_msg      TEXT          NULL,
    date_insert    TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp()
) PARTITION BY RANGE (date_insert);

CREATE INDEX idx_cat_server_health_lookup
ON fdw.cat_server_health (id_server, date_insert DESC);

CREATE INDEX idx_cat_server_health_ip_lookup
ON fdw.cat_server_health (ip_server, port, date_insert DESC);

COMMENT ON TABLE fdw.cat_server_health
IS 'Bitácora particionada de alcance TCP y acceso SQL por servidor generada por fdw.sp_orchestrate_discovery.';


CREATE TABLE fdw.cat_db_health (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    task_id        BIGINT        NULL,
    id_server      INT           NOT NULL,
    ip_server      VARCHAR(255)  NOT NULL,
    port           INT           NOT NULL,
    db_name        VARCHAR(255)  NOT NULL,
    is_reachable   SMALLINT      NOT NULL DEFAULT 0 CHECK (is_reachable IN (0, 1)),
    latency_ms     NUMERIC(10,2) NULL,
    error_msg      TEXT          NULL,
    date_insert    TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp()
) PARTITION BY RANGE (date_insert);

CREATE INDEX idx_cat_db_health_lookup
ON fdw.cat_db_health (ip_server, port, db_name, is_reachable, date_insert DESC);

COMMENT ON TABLE fdw.cat_db_health
IS 'Bitácora particionada de accesibilidad individual (SELECT 1) por base de datos generada por fdw.sp_orchestrate_discovery.';

SELECT prttb.fn_register_partition_policy(
    p_target_schema     => 'fdw',
    p_target_table      => 'cat_server_health',
    p_part_interval     => COALESCE((SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'), 'MONTHLY'::prttb.partition_interval),
    p_retention_period  => COALESCE((SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'), '3 mons'::INTERVAL),
    p_pre_create_amount => COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'), 12)
);

SELECT prttb.fn_register_partition_policy(
    p_target_schema     => 'fdw',
    p_target_table      => 'cat_db_health',
    p_part_interval     => COALESCE((SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'), 'MONTHLY'::prttb.partition_interval),
    p_retention_period  => COALESCE((SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'), '3 mons'::INTERVAL),
    p_pre_create_amount => COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'), 12)
);

SELECT prttb.fn_maintenance_partitions(TRUE);


-- =========================================================================================
-- 6. VISTA DETALLADA SOLICITADA: fdw.vw_log_exec_query (Incluye target_schema, target_table y task_id)
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_log_exec_query AS
SELECT l.id,
       l.task_id,
       l.batch_group_id,
       l.fetch_seq,
       l.is_last_fetch,
       s.ip_server,
       s.port,
       q.query_name,
       q.lvl_exec,
       t.target_schema,
       t.target_table,
       l.db_name,
       l.status,
       l.rows_affected,
       round(EXTRACT(EPOCH FROM (l.date_insert - l.start_time))::NUMERIC, 3) AS duration_sec,
       l.start_time,
       l.date_insert,
       l.error_msg,
       l.query_exec
FROM fdw.log_exec_query l
LEFT JOIN fdw.cat_servers s       ON s.id_server       = l.id_server
LEFT JOIN fdw.cat_queries q       ON q.id_query        = l.id_query
LEFT JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table;

COMMENT ON VIEW fdw.vw_log_exec_query IS 'Vista operativa de auditoría con esquema/tabla destino, duración, task_id y secuencia de lotes fetch.';


-- =========================================================================================
-- 7. VISTA RESUMEN DE EJECUCIONES FETCH: fdw.vw_log_fetch_summary (Primero vs Último Fetch)
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_log_fetch_summary AS
SELECT l.batch_group_id,
       MAX(l.task_id)                                                                          AS task_id,
       s.ip_server,
       s.port,
       q.query_name,
       t.target_schema,
       t.target_table,
       l.db_name,
       COUNT(*)                                                                                AS total_fetches,
       SUM(l.rows_affected)                                                                    AS total_rows_fetched,
       CASE
           WHEN bool_or(l.status = 'ERROR')    THEN 'ERROR'
           WHEN bool_or(l.status = 'CANCELED') THEN 'CANCELED'
           ELSE 'OK'
       END                                                                                     AS final_status,
       MIN(l.start_time) FILTER (WHERE l.fetch_seq = 1)                                        AS first_fetch_start_time,
       MAX(l.date_insert) FILTER (WHERE l.is_last_fetch = TRUE)                                AS last_fetch_end_time,
       round(EXTRACT(EPOCH FROM (MAX(l.date_insert) - MIN(l.start_time)))::NUMERIC, 3)         AS total_duration_sec,
       MAX(l.error_msg) FILTER (WHERE l.status <> 'OK')                                        AS failure_reason
FROM fdw.log_exec_query l
LEFT JOIN fdw.cat_servers s       ON s.id_server       = l.id_server
LEFT JOIN fdw.cat_queries q       ON q.id_query        = l.id_query
LEFT JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
WHERE l.batch_group_id IS NOT NULL
GROUP BY l.batch_group_id, s.ip_server, s.port, q.query_name, t.target_schema, t.target_table, l.db_name;

COMMENT ON VIEW fdw.vw_log_fetch_summary IS 'Resumen ejecutivo por corrida de cursor: muestra cuándo inició el primer fetch, cuándo terminó el último y estatus global.';
 
 


/* =========================================================================================
   NOMBRE      : fdw.fn_escape_conninfo_val
   ¿QUÉ HACE?  : Protege textos (como contraseñas o nombres de usuario con caracteres especiales)
                 para que puedan viajar dentro de una cadena de conexión de PostgreSQL (libpq)
                 sin romper la sintaxis ni causar errores de conexión.
   ¿QUÉ RETORNA?:
                 Retorna un valor escalar de tipo TEXT con el texto escapado y envuelto entre
                 comillas simples (por ejemplo: 'mi\\pass\'123').
   FUNCIONAMIENTO:
                 Duplica las barras invertidas (\) y las comillas simples (') según las reglas
                 oficiales de libpq y encierra el resultado entre comillas simples.

   PARÁMETROS  :
   - p_val (TEXT | Obligatorio):
       Texto original que se desea proteger antes de insertarlo en una cadena de conexión
       (conninfo). Si recibe NULL, la función retorna NULL automáticamente (STRICT).
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_escape_conninfo_val(p_val TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
STRICT
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    -- Escapa '\' y ''' según especificación libpq y envuelve en comillas simples
    RETURN '''' || replace(replace(p_val, '\', '\\'), '''', '\''') || '''';
EXCEPTION
    WHEN QUERY_CANCELED THEN
        RAISE EXCEPTION 'CANCELED [LIBPQ_ESCAPE]: Operación cancelada durante el escapado de parámetros.';
    WHEN OTHERS THEN
        RAISE EXCEPTION 'ERROR [LIBPQ_ESCAPE]: %', SQLERRM;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_escape_conninfo_val(TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_escape_conninfo_val(TEXT) IS
'¿QUÉ HACE?: Protege textos (como contraseñas con caracteres especiales) para que puedan usarse en una cadena de conexión libpq sin romper su sintaxis.
¿QUÉ RETORNA?: Retorna un valor TEXT con el texto escapado y envuelto entre comillas simples.
FUNCIONAMIENTO: Escapa barras invertidas (\) y comillas simples ('') y encierra el resultado entre comillas simples.
PARÁMETROS:
- p_val (TEXT, obligatorio): Texto original a escapar para la cadena de conexión.';

/* =========================================================================================
   NOMBRE      : fdw.fn_provision_target_table
   ¿QUÉ HACE?  : Crea físicamente en PostgreSQL la tabla destino donde se guardarán los datos
                 recolectados, configurando automáticamente su índice base, particionamiento
                 mensual/diario (en el esquema prttb) y su tabla de fotografía vigente si aplica.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA de 1 fila con 4 columnas de resultado:
                 - status (SMALLINT): 1 = Éxito, 0 = Error, -1 = Cancelado.
                 - is_partitioned (BOOLEAN): TRUE si la tabla quedó particionada, FALSE si es normal.
                 - ddl_executed (TEXT): Código SQL (CREATE SCHEMA / CREATE TABLE / CREATE INDEX) ejecutado.
                 - message (TEXT): Mensaje descriptivo del resultado de la creación.
   FUNCIONAMIENTO:
                 Lee la definición de columnas en fdw.cat_target_columns, crea el esquema y la
                 tabla física (o his_<tabla> si keep_latest_snapshot = TRUE) con ip_server
                 VARCHAR(255) para soportar IPs y DNS, asegura el índice base compuesto
                 (ip_server, port, date_insert DESC), registra la política en prttb, pre-crea
                 las particiones futuras y crea la tabla vigente con su índice por servidor.
   PARÁMETROS  :
   - p_id_target_table (INT | Default: NULL):
       ID de la tabla en fdw.cat_target_tables. Si es NULL, debes indicar p_target_schema y
       p_target_table.
   - p_target_schema (VARCHAR | Default: NULL):
       Nombre del esquema destino (ej. 'mssql' o 'psql') cuando no se pasa p_id_target_table.
   - p_target_table (VARCHAR | Default: NULL):
       Nombre de la tabla destino cuando no se pasa p_id_target_table.
   - p_is_partitioned (BOOLEAN | Default: NULL):
       Permite forzar si la tabla será particionada o no (NULL usa cat_target_tables.is_partitioned).
   - p_part_interval (prttb.partition_interval | Default: NULL):
       Frecuencia de las particiones ('HOURLY', 'DAILY', 'MONTHLY'). NULL toma fdw.config.
   - p_retention_period (INTERVAL | Default: NULL):
       Tiempo que se conservarán las particiones históricas antes de purgarlas (ej. '3 mons').
   - p_pre_create_amount (INT | Default: NULL):
       Cantidad de particiones futuras que se dejarán creadas por adelantado.
   - p_verbose (BOOLEAN | Default: FALSE):
       Reservado para modo detallado durante el aprovisionamiento.
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_provision_target_table(
    p_id_target_table   INT                      DEFAULT NULL,
    p_target_schema     VARCHAR                  DEFAULT NULL,
    p_target_table      VARCHAR                  DEFAULT NULL,
    p_is_partitioned    BOOLEAN                  DEFAULT NULL,
    p_part_interval     prttb.partition_interval DEFAULT NULL,
    p_retention_period  INTERVAL                 DEFAULT NULL,
    p_pre_create_amount INT                      DEFAULT NULL,
    p_verbose           BOOLEAN                  DEFAULT FALSE
)
RETURNS TABLE(
    status          SMALLINT,
    is_partitioned  BOOLEAN,
    ddl_executed    TEXT,
    message         TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, prttb, pg_catalog, pg_temp
AS $$
DECLARE
    v_tbl                   RECORD;
    v_cols_ddl              TEXT;
    v_has_date_insert_col   BOOLEAN := FALSE;
    v_effective_is_part     BOOLEAN;
    v_part_col              TEXT;
    v_ingest_table          TEXT;

    v_eff_interval          prttb.partition_interval;
    v_eff_retention         INTERVAL;
    v_eff_pre_create        INT;

    v_phys_exists           BOOLEAN;
    v_phys_is_partitioned   BOOLEAN;
    v_lat_exists            BOOLEAN;
    v_part_start            TIMESTAMPTZ;
    v_part_end              TIMESTAMPTZ;
    v_part_step             INTERVAL;
    v_part_fmt              TEXT;
    v_part_name             TEXT;

    v_create_schema_sql     TEXT;
    v_create_table_sql      TEXT;
    v_create_idx_sql        TEXT;
    v_create_latest_sql     TEXT;
    v_policy_msg            TEXT := '';
    v_full_ddl_log          TEXT := '';
BEGIN
    -- 1. Validar parámetros mínimos de identificación
    IF p_id_target_table IS NULL AND (NULLIF(trim(p_target_schema), '') IS NULL OR NULLIF(trim(p_target_table), '') IS NULL) THEN
        RETURN QUERY SELECT 0::SMALLINT, NULL::BOOLEAN, NULL::TEXT,
            'CRITICAL [VALIDACIÓN]: Debe proporcionar p_id_target_table o la pareja (p_target_schema, p_target_table).'::TEXT;
        RETURN;
    END IF;

    -- 2. Resolver tabla destino en el catálogo fdw.cat_target_tables
    SELECT t.id_target_table, t.target_schema, t.target_table,
           t.is_partitioned, t.partition_column, t.keep_latest_snapshot, t.is_active
    INTO v_tbl
    FROM fdw.cat_target_tables t
    WHERE (p_id_target_table IS NOT NULL AND t.id_target_table = p_id_target_table)
       OR (p_id_target_table IS NULL AND t.target_schema = trim(p_target_schema) AND t.target_table = trim(p_target_table))
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 0::SMALLINT, NULL::BOOLEAN, NULL::TEXT,
            format('CRITICAL [CATÁLOGO]: La tabla destino no está registrada en fdw.cat_target_tables (id=%s, %s.%s).',
                   COALESCE(p_id_target_table::TEXT, 'NULL'), COALESCE(p_target_schema, 'NULL'), COALESCE(p_target_table, 'NULL'));
        RETURN;
    END IF;

    IF NOT v_tbl.is_active THEN
        RETURN QUERY SELECT 0::SMALLINT, v_tbl.is_partitioned, NULL::TEXT,
            format('CRITICAL [CATÁLOGO]: La tabla destino %I.%I (id=%s) está marcada como inactiva.',
                   v_tbl.target_schema, v_tbl.target_table, v_tbl.id_target_table);
        RETURN;
    END IF;

    v_effective_is_part := COALESCE(p_is_partitioned, v_tbl.is_partitioned);
    v_part_col          := COALESCE(NULLIF(trim(v_tbl.partition_column), ''), 'date_insert');
    v_ingest_table      := CASE WHEN v_tbl.keep_latest_snapshot THEN 'his_' || v_tbl.target_table ELSE v_tbl.target_table END;

    IF p_is_partitioned IS NOT NULL AND p_is_partitioned IS DISTINCT FROM v_tbl.is_partitioned THEN
        UPDATE fdw.cat_target_tables
        SET is_partitioned = p_is_partitioned
        WHERE id_target_table = v_tbl.id_target_table;
    END IF;

    -- 3. Construir definición de columnas desde fdw.cat_target_columns
    SELECT string_agg(format('    %I %s', c.column_name, c.data_type), E',\n' ORDER BY c.column_order),
           bool_or(lower(c.column_name) = 'date_insert')
    INTO v_cols_ddl, v_has_date_insert_col
    FROM fdw.cat_target_columns c
    WHERE c.id_target_table = v_tbl.id_target_table;

    IF v_cols_ddl IS NULL THEN
        RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, NULL::TEXT,
            format('CRITICAL [METADATOS]: La tabla %I.%I (id=%s) no tiene columnas definidas en fdw.cat_target_columns.',
                   v_tbl.target_schema, v_tbl.target_table, v_tbl.id_target_table);
        RETURN;
    END IF;

    IF lower(v_tbl.target_schema) IN ('pg_catalog', 'information_schema', 'pg_toast') THEN
        RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, NULL::TEXT,
            format('CRITICAL [SEGURIDAD]: Esquema destino prohibido: %I.', v_tbl.target_schema);
        RETURN;
    END IF;

    -- 4. Verificar existencia física de la tabla de ingesta/histórica
    SELECT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = v_tbl.target_schema
          AND c.relname = v_ingest_table
          AND c.relkind IN ('r', 'p')
    ),
    EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_partitioned_table pt ON pt.partrelid = c.oid
        WHERE n.nspname = v_tbl.target_schema
          AND c.relname = v_ingest_table
    )
    INTO v_phys_exists, v_phys_is_partitioned;

    IF v_phys_exists THEN
        IF v_phys_is_partitioned <> v_effective_is_part THEN
            v_effective_is_part := v_phys_is_partitioned;
            UPDATE fdw.cat_target_tables
            SET is_partitioned = v_phys_is_partitioned
            WHERE id_target_table = v_tbl.id_target_table;
        END IF;

        v_full_ddl_log := format('-- [INFO] La tabla de ingesta %I.%I ya existe físicamente (Particionada: %s).',
                                 v_tbl.target_schema, v_ingest_table, v_effective_is_part);
    ELSE
        v_create_schema_sql := format('CREATE SCHEMA IF NOT EXISTS %I;', v_tbl.target_schema);
        EXECUTE v_create_schema_sql;
        v_full_ddl_log := v_create_schema_sql || E'\n\n';

        v_create_table_sql := format(
E'CREATE TABLE %I.%I (\n' ||
E'    id        BIGINT GENERATED ALWAYS AS IDENTITY,\n' ||
E'    ip_server VARCHAR(255) NOT NULL,\n' ||
E'    port      INT  NOT NULL,\n' ||
E'%s%s\n' ||
E')%s;',
            v_tbl.target_schema,
            v_ingest_table,
            v_cols_ddl,
            CASE WHEN NOT v_has_date_insert_col
                 THEN E',\n    date_insert TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()'
                 ELSE ''
            END,
            CASE WHEN v_effective_is_part
                 THEN format(E'\nPARTITION BY RANGE (%I)', v_part_col)
                 ELSE ''
            END
        );

        EXECUTE v_create_table_sql;
        v_full_ddl_log := v_full_ddl_log || v_create_table_sql;
    END IF;

    -- 5. Garantizar índice base (ip_server, port, date_insert DESC) en la tabla de ingesta/histórica
    v_create_idx_sql := format(
        'CREATE INDEX IF NOT EXISTS %I ON %I.%I (ip_server, port, date_insert DESC);',
        left('idx_' || v_tbl.target_schema || '_' || v_ingest_table || '_srv_dt', 63),
        v_tbl.target_schema,
        v_ingest_table
    );
    EXECUTE v_create_idx_sql;
    v_full_ddl_log := v_full_ddl_log || E'\n' || v_create_idx_sql;

    -- 6. Registrar política y pre-crear particiones en prttb si aplica
    IF v_effective_is_part THEN
        SELECT COALESCE(
            p_part_interval,
            (SELECT part_interval FROM prttb.ctl_partition_policy WHERE target_schema = v_tbl.target_schema AND target_table = v_ingest_table),
            (SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'),
            'MONTHLY'::prttb.partition_interval
        ) INTO v_eff_interval;

        SELECT COALESCE(
            p_retention_period,
            (SELECT retention_period FROM prttb.ctl_partition_policy WHERE target_schema = v_tbl.target_schema AND target_table = v_ingest_table),
            (SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'),
            '3 mons'::INTERVAL
        ) INTO v_eff_retention;

        SELECT COALESCE(
            p_pre_create_amount,
            (SELECT pre_create_amount FROM prttb.ctl_partition_policy WHERE target_schema = v_tbl.target_schema AND target_table = v_ingest_table),
            (SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'),
            12
        ) INTO v_eff_pre_create;

        IF v_eff_pre_create < 0 THEN
            RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, v_full_ddl_log,
                'CRITICAL [VALIDACIÓN]: p_pre_create_amount no puede ser negativo.'::TEXT;
            RETURN;
        END IF;

        v_policy_msg := prttb.fn_register_partition_policy(
            p_target_schema     => v_tbl.target_schema,
            p_target_table      => v_ingest_table,
            p_part_interval     => v_eff_interval,
            p_retention_period  => v_eff_retention,
            p_pre_create_amount => v_eff_pre_create
        );

        IF v_eff_interval::TEXT = 'DAILY' THEN
            v_part_start := date_trunc('day', CURRENT_DATE);
            v_part_step  := INTERVAL '1 day';
            v_part_fmt   := 'YYYY_MM_DD';
        ELSIF v_eff_interval::TEXT = 'YEARLY' THEN
            v_part_start := date_trunc('year', CURRENT_DATE);
            v_part_step  := INTERVAL '1 year';
            v_part_fmt   := 'YYYY';
        ELSE
            v_part_start := date_trunc('month', CURRENT_DATE);
            v_part_step  := INTERVAL '1 month';
            v_part_fmt   := 'YYYY_MM';
        END IF;

        FOR idx IN 0..GREATEST(v_eff_pre_create, 1) LOOP
            v_part_end  := v_part_start + v_part_step;
            v_part_name := left(v_tbl.target_schema || '_' || v_ingest_table || '_' || to_char(v_part_start, v_part_fmt), 63);
            IF to_regclass('prttb.' || v_part_name) IS NULL THEN
                EXECUTE format(
                    'CREATE TABLE prttb.%I PARTITION OF %I.%I FOR VALUES FROM (%L) TO (%L);',
                    v_part_name, v_tbl.target_schema, v_ingest_table, v_part_start, v_part_end
                );
            END IF;
            v_part_start := v_part_end;
        END LOOP;

        v_full_ddl_log := v_full_ddl_log || E'\n\n-- [PRTTB POLICY]: ' || v_policy_msg ||
                          format(' (Interval: %s | Retention: %s | Pre-Create: %s | Partitions: prttb.%s_%s_*)',
                                 v_eff_interval, v_eff_retention, v_eff_pre_create, v_tbl.target_schema, v_ingest_table);
    END IF;

    -- 7. Crear tabla de fotografía vigente con su índice por (ip_server, port) si keep_latest_snapshot = TRUE
    IF v_tbl.keep_latest_snapshot THEN
        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = v_tbl.target_schema
              AND c.relname = v_tbl.target_table
              AND c.relkind IN ('r', 'p')
        ) INTO v_lat_exists;

        IF NOT v_lat_exists THEN
            EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I;', v_tbl.target_schema);

            v_create_latest_sql := format(
E'CREATE TABLE %I.%I (\n' ||
E'    id        BIGINT GENERATED ALWAYS AS IDENTITY,\n' ||
E'    ip_server VARCHAR(255) NOT NULL,\n' ||
E'    port      INT  NOT NULL,\n' ||
E'%s%s\n' ||
E');\n' ||
E'CREATE INDEX %I ON %I.%I (ip_server, port);',
                v_tbl.target_schema,
                v_tbl.target_table,
                v_cols_ddl,
                CASE WHEN NOT v_has_date_insert_col
                     THEN E',\n    date_insert TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()'
                     ELSE ''
                END,
                left('idx_' || v_tbl.target_schema || '_' || v_tbl.target_table || '_srv', 63),
                v_tbl.target_schema,
                v_tbl.target_table
            );

            EXECUTE v_create_latest_sql;
            v_full_ddl_log := v_full_ddl_log || E'\n\n-- [CURRENT SNAPSHOT TABLE]:\n' || v_create_latest_sql;
        ELSE
            v_full_ddl_log := v_full_ddl_log || format(E'\n\n-- [INFO] La tabla vigente %I.%I ya existe físicamente.',
                                                       v_tbl.target_schema, v_tbl.target_table);
        END IF;
    END IF;

    RETURN QUERY SELECT
        1::SMALLINT,
        v_effective_is_part,
        v_full_ddl_log,
        format('SUCCESS: Aprovisionado %I.%I (Snapshot Vigente: %s).',
               v_tbl.target_schema, v_ingest_table, v_tbl.keep_latest_snapshot);

EXCEPTION
    WHEN QUERY_CANCELED THEN
        RETURN QUERY SELECT (-1)::SMALLINT, v_effective_is_part, v_full_ddl_log,
            format('CANCELED [PROVISION_TABLE]: %s', SQLERRM);
    WHEN OTHERS THEN
        RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, v_full_ddl_log,
            format('ERROR [PROVISION_TABLE]: %s', SQLERRM);
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_provision_target_table(INT, VARCHAR, VARCHAR, BOOLEAN, prttb.partition_interval, INTERVAL, INT, BOOLEAN) FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_provision_target_table(INT, VARCHAR, VARCHAR, BOOLEAN, prttb.partition_interval, INTERVAL, INT, BOOLEAN) IS
'¿QUÉ HACE?: Crea físicamente la tabla destino (histórica particionada en prttb con índice base compuesto y/o tabla de foto vigente) soportando IP y DNS en ip_server VARCHAR(255).
¿QUÉ RETORNA?: Retorna una TABLA de 1 fila con 4 columnas (status, is_partitioned, ddl_executed, message).
FUNCIONAMIENTO: Construye el DDL desde cat_target_tables y cat_target_columns, crea el índice base (ip_server, port, date_insert DESC) en la tabla de ingesta/histórica, registra la política en prttb y pre-crea las particiones futuras.
PARÁMETROS:
- p_id_target_table (INT, default NULL): ID en fdw.cat_target_tables (opcional si se pasa esquema y tabla).
- p_target_schema (VARCHAR, default NULL): Nombre del esquema destino (ej. mssql, psql).
- p_target_table (VARCHAR, default NULL): Nombre de la tabla destino.
- p_is_partitioned (BOOLEAN, default NULL): NULL = Usa lo definido en cat_target_tables | TRUE/FALSE = Fuerza particionamiento.
- p_part_interval (prttb.partition_interval, default NULL): Intervalo de partición (HOURLY, DAILY, MONTHLY); NULL usa fdw.config.
- p_retention_period (INTERVAL, default NULL): Tiempo de retención (ej. 3 mons); NULL usa fdw.config.
- p_pre_create_amount (INT, default NULL): Particiones futuras a pre-crear; NULL usa fdw.config.
- p_verbose (BOOLEAN, default FALSE): Modo detallado.';



/* =========================================================================================
   NOMBRE      : fdw.fn_convert_versions
   ¿QUÉ HACE?  : Enruta deterministamente la normalización de versiones hacia la función
                 estándar del driver: fdw.fn_driver_<dbms_code_lower>_version(TEXT).
   ¿QUÉ RETORNA?:
                 Retorna un número escalar de tipo BIGINT normalizado para comparación.
   FUNCIONAMIENTO:
                 Resuelve el dbms_code desde fdw.cat_dbms, valida que cumpla ^[a-z0-9_]+$ y
                 que exista fdw.fn_driver_<code_lower>_version(TEXT) en pg_proc, y delega
                 el parseo de la versión al driver específico del motor.
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_convert_versions(
    p_rdbms   TEXT,
    p_version TEXT DEFAULT '0'
)
RETURNS BIGINT
LANGUAGE plpgsql
STABLE
STRICT
PARALLEL SAFE
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    v_code_lower   TEXT;
    v_func_name    TEXT;
    v_version_int  BIGINT;
BEGIN
    IF NULLIF(trim(p_rdbms), '') IS NULL THEN
        RAISE EXCEPTION 'Favor de colocar un RDBMS válido registrado en fdw.cat_dbms.';
    END IF;

    SELECT lower(trim(d.dbms_code))
    INTO v_code_lower
    FROM fdw.cat_dbms d
    WHERE lower(d.dbms_code) = lower(trim(p_rdbms))
       OR lower(d.name)      = lower(trim(p_rdbms))
    LIMIT 1;

    IF v_code_lower IS NULL THEN
        RAISE EXCEPTION 'Motor "%" no registrado en fdw.cat_dbms.', p_rdbms;
    END IF;

    IF v_code_lower !~ '^[a-z0-9_]+$' THEN
        RAISE EXCEPTION 'Código de motor inválido ("%"). Solo se permiten [a-z0-9_].', v_code_lower;
    END IF;

    v_func_name := 'fn_driver_' || v_code_lower || '_version';

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'fdw'
          AND p.proname = v_func_name
          AND p.prokind = 'f'
    ) THEN
        RAISE EXCEPTION 'Contrato de driver incompleto: no existe la función fdw.%(TEXT).', v_func_name;
    END IF;

    EXECUTE format('SELECT fdw.%I($1);', v_func_name)
    INTO v_version_int
    USING COALESCE(NULLIF(trim(p_version), ''), '0');

    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_convert_versions(TEXT, TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_convert_versions(TEXT, TEXT) IS
'¿QUÉ HACE?: Enruta deterministamente la conversión de una versión en texto hacia la función propia del driver del motor (fdw.fn_driver_<dbms_code>_version) para obtener un entero BIGINT comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT con la versión normalizada.
FUNCIONAMIENTO: Resuelve dbms_code en fdw.cat_dbms, valida el contrato de la función driver en pg_proc y ejecuta el parseo específico de ese motor.
PARÁMETROS:
- p_rdbms (TEXT, obligatorio): Código o nombre del motor registrado en fdw.cat_dbms (ej. PSQL, MSSQL, MYSQL).
- p_version (TEXT, default 0): Texto de la versión a normalizar (ej. 16.4, 15.0.4510.2, 8.0.36).';



-- select fdw.fn_convert_versions('PSQL','1');
-- select fdw.fn_convert_versions('MSSQL','1');



/* =========================================================================================
   NOMBRE      : fdw.fn_rebuild_driver_dispatchers
   ¿QUÉ HACE?  : Valida el contrato completo de cada driver registrado en fdw.cat_dbms,
                 actualiza automáticamente el check is_driver_installed y recompila los
                 despachadores estáticos fdw.sp_dispatch_driver_exec y
                 fdw.sp_dispatch_driver_probe.
   ¿QUÉ RETORNA?:
                 Retorna VOID.
   FUNCIONAMIENTO:
                 Verifica en pg_catalog.pg_proc que existan las 3 rutinas obligatorias del
                 contrato (fn_driver_<code>_version, sp_driver_<code>_exec y
                 sp_driver_<code>_probe); actualiza is_driver_installed y driver_verified_at
                 en fdw.cat_dbms y compila las llamadas CALL estáticas para cada driver válido.
   PARÁMETROS  :
   - Ninguno.
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_rebuild_driver_dispatchers()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    r_drv          RECORD;
    v_has_version  BOOLEAN;
    v_has_exec     BOOLEAN;
    v_has_probe    BOOLEAN;
    v_is_complete  BOOLEAN;
    v_exec_cases   TEXT := '';
    v_probe_cases  TEXT := '';
    v_exec_ddl     TEXT;
    v_probe_ddl    TEXT;
BEGIN
    -- 1. Validar contrato completo (3 rutinas) por cada motor en cat_dbms y actualizar check de instalación
    FOR r_drv IN
        SELECT d.id_dbms,
               lower(trim(d.dbms_code)) AS code_lower,
               d.is_driver_installed
        FROM fdw.cat_dbms d
        WHERE lower(trim(d.dbms_code)) ~ '^[a-z0-9_]+$'
        ORDER BY d.id_dbms
    LOOP
        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_proc p
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'fdw'
              AND p.proname = 'fn_driver_' || r_drv.code_lower || '_version'
              AND p.prokind = 'f'
        ) INTO v_has_version;

        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_proc p
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'fdw'
              AND p.proname = 'sp_driver_' || r_drv.code_lower || '_exec'
              AND p.prokind = 'p'
        ) INTO v_has_exec;

        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_proc p
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'fdw'
              AND p.proname = 'sp_driver_' || r_drv.code_lower || '_probe'
              AND p.prokind = 'p'
        ) INTO v_has_probe;

        v_is_complete := (v_has_version AND v_has_exec AND v_has_probe);

        UPDATE fdw.cat_dbms
        SET is_driver_installed = v_is_complete,
            driver_verified_at  = CASE WHEN v_is_complete THEN clock_timestamp() ELSE NULL END
        WHERE id_dbms = r_drv.id_dbms
          AND (is_driver_installed IS DISTINCT FROM v_is_complete
               OR (v_is_complete AND driver_verified_at IS NULL));

        IF v_has_exec THEN
            v_exec_cases := v_exec_cases || format(
                E'        WHEN %L THEN\n            CALL fdw.%I(p_ctx);\n',
                r_drv.code_lower,
                'sp_driver_' || r_drv.code_lower || '_exec'
            );
        END IF;

        IF v_has_probe THEN
            v_probe_cases := v_probe_cases || format(
                E'        WHEN %L THEN\n            CALL fdw.%I(p_ctx);\n',
                r_drv.code_lower,
                'sp_driver_' || r_drv.code_lower || '_probe'
            );
        END IF;
    END LOOP;

    -- 2. Compilar despachador estático de ejecución remota (habilita COMMIT por lote dentro del driver)
    v_exec_ddl := format($sql$
CREATE OR REPLACE PROCEDURE fdw.sp_dispatch_driver_exec(
    IN p_dbms_code TEXT,
    IN p_ctx       JSONB
)
LANGUAGE plpgsql
AS $body$
BEGIN
    CASE lower(trim(p_dbms_code))
%s        ELSE
            RAISE EXCEPTION 'Contrato de driver incompleto: no existe fdw.sp_driver_%%_exec(JSONB).', lower(trim(p_dbms_code));
    END CASE;
END;
$body$;
REVOKE EXECUTE ON PROCEDURE fdw.sp_dispatch_driver_exec(TEXT, JSONB) FROM PUBLIC;
    $sql$, v_exec_cases);

    EXECUTE v_exec_ddl;

    -- 3. Compilar despachador estático de sondas DB_PROBE
    v_probe_ddl := format($sql$
CREATE OR REPLACE PROCEDURE fdw.sp_dispatch_driver_probe(
    IN p_dbms_code TEXT,
    IN p_ctx       JSONB
)
LANGUAGE plpgsql
AS $body$
BEGIN
    CASE lower(trim(p_dbms_code))
%s        ELSE
            RAISE EXCEPTION 'Contrato de driver incompleto: no existe fdw.sp_driver_%%_probe(JSONB).', lower(trim(p_dbms_code));
    END CASE;
END;
$body$;
REVOKE EXECUTE ON PROCEDURE fdw.sp_dispatch_driver_probe(TEXT, JSONB) FROM PUBLIC;
    $sql$, v_probe_cases);

    EXECUTE v_probe_ddl;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_rebuild_driver_dispatchers() FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_rebuild_driver_dispatchers() IS
'¿QUÉ HACE?: Valida el contrato de los drivers en pg_proc, marca is_driver_installed en fdw.cat_dbms y recompila los despachadores estáticos.
¿QUÉ RETORNA?: Retorna VOID.
FUNCIONAMIENTO: Comprueba la existencia de fn_driver_<code>_version, sp_driver_<code>_exec y sp_driver_<code>_probe; actualiza cat_dbms y genera ramas CALL estáticas.
PARÁMETROS: Ninguno.';



CREATE OR REPLACE FUNCTION fdw.fn_trg_rebuild_driver_dispatchers()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, pg_catalog, pg_temp
AS $$
BEGIN
    -- 1. Evitar recursión cuando fn_rebuild_driver_dispatchers() actualiza is_driver_installed
    IF pg_trigger_depth() > 1 THEN
        RETURN NULL;
    END IF;

    -- 2. Revalidar contrato de drivers y recompilar despachadores estáticos
    PERFORM fdw.fn_rebuild_driver_dispatchers();
    RETURN NULL;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_trg_rebuild_driver_dispatchers() FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_trg_rebuild_driver_dispatchers() IS
'¿QUÉ HACE?: Trigger que certifica drivers y recompila despachadores estáticos al insertar o modificar motores en fdw.cat_dbms.
¿QUÉ RETORNA?: Retorna NULL (Trigger AFTER INSERT OR UPDATE).
FUNCIONAMIENTO: Protege contra recursión mediante pg_trigger_depth() e invoca fdw.fn_rebuild_driver_dispatchers().
PARÁMETROS: Ninguno.';

DROP TRIGGER IF EXISTS trg_rebuild_driver_dispatchers ON fdw.cat_dbms;
CREATE TRIGGER trg_rebuild_driver_dispatchers
AFTER INSERT OR UPDATE OF dbms_code, is_supported ON fdw.cat_dbms
FOR EACH STATEMENT
EXECUTE FUNCTION fdw.fn_trg_rebuild_driver_dispatchers();



/* =========================================================================================
   NOMBRE      : fdw.sp_execute_remote_query
   ¿QUÉ HACE?  : Orquestador unitario que valida topología, credenciales, compatibilidad de
                 versión y metadatos de destino, y delega la ejecución remota al driver
                 estándar del motor registrado en fdw.cat_dbms mediante despacho estático.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). El driver inserta los datos en la
                 tabla destino, registra cada ejecución/lote en fdw.log_exec_query y muestra
                 avance en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Valida servidor/credencial/driver en pg_proc, resuelve ip_server (IP o DNS)
                 como texto directo, default_db (cat_servers -> cat_dbms) y versión efectiva
                 (cat_versions -> cat_servers -> cat_dbms), descifra la contraseña en RAM,
                 empaqueta el contexto en JSONB y transfiere el control a
                 fdw.sp_dispatch_driver_exec(dbms_code, ctx) para habilitar COMMIT por lote.
   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor destino en fdw.cat_servers.
   - p_id_query (INT | Obligatorio):
       ID de la consulta a ejecutar en fdw.cat_queries.
   - p_db_name (VARCHAR | Default: NULL):
       Nombre de la base de datos donde correrá la consulta. NULL usa cat_servers.default_db
       o hereda fdw.cat_dbms.default_db.
   - p_vault_key (TEXT | Default: NULL):
       Llave maestra para descifrar la contraseña del servidor. NULL lee SET fdw.vault_key.
   - p_verbose (BOOLEAN | Default: FALSE):
       TRUE imprime paso a paso el avance, lotes y errores | FALSE ejecución silenciosa.
   - p_task_id (BIGINT | Default: NULL):
       ID de tarea asignado por el orquestador (fdw.job_tasks.task_id); NULL en ejecuciones manuales.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_execute_remote_query(
    IN p_id_server INT,
    IN p_id_query  INT,
    IN p_db_name   VARCHAR DEFAULT NULL,
    IN p_vault_key TEXT    DEFAULT NULL,
    IN p_verbose   BOOLEAN DEFAULT FALSE,
    IN p_task_id   BIGINT  DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv               RECORD;
    v_qry               RECORD;
    v_db_name           TEXT;
    v_ingest_table      TEXT;

    -- Configuración global y válvulas de control
    v_app_name          TEXT;
    v_conn_timeout      INT;
    v_stmt_timeout      INT;
    v_lock_timeout      INT;
    v_client_encoding   TEXT;
    v_sslmode           TEXT;
    v_user_mapping      TEXT;
    v_tds_version       TEXT;
    v_eff_delay_ms      INT;
    v_max_delay_ms      INT;

    -- Bóveda Zero-Trust (solo en RAM local)
    v_vault_key         TEXT;
    v_plain_password    TEXT;

    -- Identificadores y normalización
    v_batch_group_id    BIGINT;
    v_srv_ver_big       BIGINT;
    v_min_ver_big       BIGINT;
    v_max_ver_big       BIGINT;

    -- Enrutamiento determinista del driver
    v_insert_cols       TEXT;
    v_typed_cols_def    TEXT;
    v_clean_query       TEXT;
    v_proc_name         TEXT;
    v_ctx               JSONB;
BEGIN
    -- 1. Configurar entorno de ejecución y silenciar logs con credenciales en RAM
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    IF p_verbose THEN
        RAISE NOTICE '[VANGUARD] Iniciando ejecución -> id_server=% | id_query=% | db_override=% | task_id=%',
            p_id_server, p_id_query, COALESCE(p_db_name, '<DEFAULT>'), COALESCE(p_task_id::TEXT, 'MANUAL');
    END IF;

    -- 2. Validar Servidor, DBMS, Contrato Driver y Credencial (ip_server directo como texto para IP/DNS)
    SELECT s.id_server, s.ip_server, s.ip_server AS ip_text, s.port,
           COALESCE(
               NULLIF(trim(s.default_db), ''),
               NULLIF(trim(d.default_db), ''),
               'postgres'
           ) AS default_db,
           COALESCE(
               (SELECT substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)')
                FROM fdw.cat_versions v
                WHERE v.ip_server = s.ip_server
                  AND v.port      = s.port
                ORDER BY v.date_insert DESC LIMIT 1),
               NULLIF(substring(s.server_version FROM '([0-9]+(?:\.[0-9]+)*)'), ''),
               NULLIF(trim(d.fallback_version), ''),
               '1.0'
           ) AS server_version_raw,
           COALESCE(s.custom_params, '{}'::jsonb) AS custom_params,
           upper(d.name) AS dbms_name,
           lower(trim(d.dbms_code)) AS dbms_code_lower,
           d.is_supported, d.is_driver_installed,
           l.id_credential, l.auth_user, l.auth_password, l.is_active AS cred_active
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
    JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
    WHERE s.id_server = p_id_server
      AND s.is_active = TRUE;

    IF NOT FOUND THEN
        RAISE WARNING 'CRITICAL [TOPOLOGÍA]: El servidor id_server=% no existe o está inactivo.', p_id_server;
        RETURN;
    END IF;

    IF NOT v_srv.cred_active THEN
        RAISE WARNING 'CRITICAL [BÓVEDA]: La credencial id_credential=% está inactiva.', v_srv.id_credential;
        RETURN;
    END IF;

    IF NOT v_srv.is_driver_installed THEN
        RAISE WARNING 'CRITICAL [DRIVER]: El motor % (%) no tiene su driver instalado/certificado en fdw.cat_dbms.', v_srv.dbms_name, v_srv.dbms_code_lower;
        RETURN;
    END IF;

    IF NOT v_srv.is_supported OR v_srv.dbms_code_lower !~ '^[a-z0-9_]+$' THEN
        RAISE WARNING 'CRITICAL [DBMS]: Motor % no soportado o código inválido (%).', v_srv.dbms_name, v_srv.dbms_code_lower;
        RETURN;
    END IF;

    v_proc_name := 'sp_driver_' || v_srv.dbms_code_lower || '_exec';

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'fdw'
          AND p.proname = v_proc_name
          AND p.prokind = 'p'
    ) THEN
        RAISE WARNING 'CRITICAL [DRIVER CONTRACT]: Procedimiento fdw.%(JSONB) no encontrado.', v_proc_name;
        RETURN;
    END IF;

    -- 3. Validar Query, Tabla Destino y Compatibilidad de Versiones
    SELECT q.id_query, q.query_name, q.query, q.id_target_table,
           t.target_schema, t.target_table, t.keep_latest_snapshot,
           q.lvl_exec,
           COALESCE(q.fetch_batch_size, 0) AS fetch_batch_size,
           COALESCE(q.fetch_delay_ms, 0)   AS fetch_delay_ms,
           NULLIF(trim(q.pagination_column), '') AS pagination_column,
           q.statement_timeout_ms, q.lock_timeout_ms,
           q.min_version, q.max_version,
           upper(d.name) AS dbms_name
    INTO v_qry
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d          ON d.id_dbms         = q.id_dbms
    JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
    WHERE q.id_query  = p_id_query
      AND q.is_active = TRUE
      AND t.is_active = TRUE;

    IF NOT FOUND THEN
        RAISE WARNING 'CRITICAL [CATÁLOGO]: La query id_query=% o su tabla destino no existen o están inactivas.', p_id_query;
        RETURN;
    END IF;

    IF v_qry.dbms_name <> v_srv.dbms_name THEN
        RAISE WARNING 'CRITICAL [DBMS]: La query % (%) no coincide con el motor del servidor (%).', p_id_query, v_qry.dbms_name, v_srv.dbms_name;
        RETURN;
    END IF;

    v_ingest_table := CASE WHEN v_qry.keep_latest_snapshot THEN 'his_' || v_qry.target_table ELSE v_qry.target_table END;

    v_srv_ver_big := fdw.fn_convert_versions(v_srv.dbms_code_lower, v_srv.server_version_raw);
    v_min_ver_big := fdw.fn_convert_versions(v_srv.dbms_code_lower, v_qry.min_version);
    v_max_ver_big := fdw.fn_convert_versions(v_srv.dbms_code_lower, v_qry.max_version);

    IF v_qry.query_name NOT IN ('cat_versions', 'cat_databases')
       AND (v_srv_ver_big < v_min_ver_big OR v_srv_ver_big > v_max_ver_big) THEN
        RAISE WARNING 'CRITICAL [VERSIÓN]: La query "%" requiere [% - %] (norm: % - %), servidor % tiene % (norm: %).',
            v_qry.query_name, v_qry.min_version, v_qry.max_version, v_min_ver_big, v_max_ver_big,
            p_id_server, v_srv.server_version_raw, v_srv_ver_big;
        RETURN;
    END IF;

    -- 4. Resolver Base de Datos Destino
    IF v_qry.lvl_exec = 'SERVER' OR NULLIF(trim(p_db_name), '') IS NULL THEN
        v_db_name := v_srv.default_db;
    ELSE
        SELECT d.db_name INTO v_db_name
        FROM fdw.cat_databases d
        WHERE d.ip_server      = v_srv.ip_server
          AND d.port           = v_srv.port
          AND lower(d.db_name) = lower(trim(p_db_name))
          AND d.status         = 1
        ORDER BY (d.date_insert >= current_date) DESC, d.date_insert DESC
        LIMIT 1;

        IF NOT FOUND THEN
            RAISE WARNING 'CRITICAL [TOPOLOGÍA]: La BD "%" no existe con status=1 en fdw.cat_databases para %:%.', trim(p_db_name), v_srv.ip_text, v_srv.port;
            RETURN;
        END IF;
    END IF;

    -- 5. Construir Lista de Columnas
    SELECT string_agg(format('%I', c.column_name), ', ' ORDER BY c.column_order),
           string_agg(format('    %I %s', c.column_name, c.data_type), E',\n' ORDER BY c.column_order)
    INTO v_insert_cols, v_typed_cols_def
    FROM fdw.cat_target_columns c
    WHERE c.id_target_table = v_qry.id_target_table;

    IF v_insert_cols IS NULL THEN
        RAISE WARNING 'CRITICAL [METADATOS]: La tabla destino %.% no tiene columnas en fdw.cat_target_columns.', v_qry.target_schema, v_qry.target_table;
        RETURN;
    END IF;

    -- 6. Cargar Configuración Global y Descifrar Contraseña en Memoria Privada RAM
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'application_name'), 'SQLMeta Tracker') INTO v_app_name;
    SELECT COALESCE((v_srv.custom_params ->> 'connection_timeout')::INT, (SELECT value::INT FROM fdw.config WHERE name = 'default_connection_timeout'), 3) INTO v_conn_timeout;
    SELECT COALESCE(v_qry.statement_timeout_ms, (SELECT value::INT FROM fdw.config WHERE name = 'default_statement_timeout'), 1200000) INTO v_stmt_timeout;
    SELECT COALESCE(v_qry.lock_timeout_ms, (SELECT value::INT FROM fdw.config WHERE name = 'default_lock_timeout'), 5000) INTO v_lock_timeout;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'default_client_encoding'), 'utf8') INTO v_client_encoding;
    SELECT COALESCE(v_srv.custom_params ->> 'sslmode', (SELECT value FROM fdw.config WHERE name = 'default_sslmode'), 'prefer') INTO v_sslmode;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'user_mapping_tds_fdw'), 'postgres') INTO v_user_mapping;
    SELECT COALESCE(v_srv.custom_params ->> 'tds_version', (SELECT value FROM fdw.config WHERE name = 'tds_version'), '7.4') INTO v_tds_version;
    SELECT COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'max_fetch_delay_ms'), 5000) INTO v_max_delay_ms;

    v_eff_delay_ms := LEAST(
        GREATEST(
            CASE WHEN v_qry.fetch_delay_ms > 0 THEN v_qry.fetch_delay_ms
                 ELSE COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_fetch_delay_ms'), 0)
            END,
            0
        ),
        v_max_delay_ms
    );

    v_vault_key := COALESCE(NULLIF(p_vault_key, ''), NULLIF(current_setting('fdw.vault_key', true), ''));
    IF v_vault_key IS NULL THEN
        RAISE WARNING 'CRITICAL [SEGURIDAD]: Llave de bóveda no proporcionada (p_vault_key o SET fdw.vault_key).';
        RETURN;
    END IF;

    BEGIN
        v_plain_password := fdw.pgp_sym_decrypt(v_srv.auth_password, v_vault_key);
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'CRITICAL [BÓVEDA]: Fallo al descifrar la credencial con la llave proporcionada.';
        RETURN;
    END;

    v_clean_query    := regexp_replace(trim(v_qry.query), ';\s*$', '');
    v_batch_group_id := abs(hashtextextended(format('%s|%s|%s|%s', pg_backend_pid(), clock_timestamp(), p_id_server, p_id_query), 0));

    IF p_verbose THEN
        RAISE NOTICE '[VANGUARD] Objetivo validado -> Motor=% | Host=%:% | BD=% | Versión=% (norm: %) | Ingesta=%.% | BatchSize=% | Delay=%ms | Driver=fdw.%',
            v_srv.dbms_name, v_srv.ip_text, v_srv.port, v_db_name, v_srv.server_version_raw, v_srv_ver_big,
            v_qry.target_schema, v_ingest_table, v_qry.fetch_batch_size, v_eff_delay_ms, v_proc_name;
    END IF;

    -- 7. Empaquetar Contexto Extensible JSONB y Delegar mediante CALL Estático (soporta COMMIT por lote)
    v_ctx := jsonb_build_object(
        'id_server',          v_srv.id_server,
        'ip_text',            v_srv.ip_text,
        'port',               v_srv.port,
        'server_version_raw', v_srv.server_version_raw,
        'custom_params',      v_srv.custom_params,
        'auth_user',          v_srv.auth_user,
        'plain_password',     v_plain_password,
        'db_name',            v_db_name,
        'id_query',           v_qry.id_query,
        'target_schema',      v_qry.target_schema,
        'ingest_table',       v_ingest_table,
        'insert_cols',        v_insert_cols,
        'typed_cols_def',     v_typed_cols_def,
        'clean_query',        v_clean_query,
        'fetch_batch_size',   v_qry.fetch_batch_size,
        'eff_delay_ms',       v_eff_delay_ms,
        'pagination_column',  v_qry.pagination_column,
        'batch_group_id',     v_batch_group_id,
        'app_name',           v_app_name,
        'conn_timeout',       v_conn_timeout,
        'stmt_timeout',       v_stmt_timeout,
        'lock_timeout',       v_lock_timeout,
        'client_encoding',    v_client_encoding,
        'sslmode',            v_sslmode,
        'user_mapping',       v_user_mapping,
        'tds_version',        v_tds_version,
        'task_id',            p_task_id,
        'verbose',            p_verbose
    );

    CALL fdw.sp_dispatch_driver_exec(v_srv.dbms_code_lower, v_ctx);
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_execute_remote_query(INT, INT, VARCHAR, TEXT, BOOLEAN, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_execute_remote_query(INT, INT, VARCHAR, TEXT, BOOLEAN, BIGINT) IS
'¿QUÉ HACE?: Valida topología, credenciales, compatibilidad de versión y metadatos, y delega la ejecución remota al driver estándar fdw.sp_driver_<dbms_code>_exec(JSONB).
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). El driver inserta los datos en la tabla destino, audita en fdw.log_exec_query y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Resuelve ip_server (IP o DNS) como texto directo, default_db (cat_servers -> cat_dbms) y versión efectiva, descifra la credencial en RAM, empaqueta el contexto en JSONB e invoca fdw.sp_dispatch_driver_exec.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_id_query (INT, obligatorio): ID de la consulta en fdw.cat_queries.
- p_db_name (VARCHAR, default NULL): Base de datos destino; NULL usa cat_servers.default_db o cat_dbms.default_db.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL lee SET fdw.vault_key.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso detallado en consola | FALSE = Silencioso.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks; NULL en ejecuciones manuales.';


REVOKE ALL ON SCHEMA fdw FROM PUBLIC;


 
 
/* =========================================================================================
   DBA SQUAD: VANGUARD BLACK-OPS — REGISTRO OFICIAL DE cat_databases Y cat_versions
   Maestras en: fdw | Particiones en: prttb | Estructura homologada sin id_exec
========================================================================================= */
 
-- 2. Registrar en fdw.cat_target_tables (is_partitioned = TRUE -> Maestra en fdw, particiones en prttb)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, description)
VALUES 
    ('fdw', 'cat_databases', TRUE, 'Inventario diario particionado de bases de datos y su estatus por servidor'),
    ('fdw', 'cat_versions',  TRUE, 'Inventario diario particionado de versiones de motor por servidor')
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned = EXCLUDED.is_partitioned,
    description    = EXCLUDED.description,
    is_active      = TRUE;

-- 3. Registrar sus columnas exactas en fdw.cat_target_columns
--    fdw.cat_databases quedará con: id, ip_server, port, db_name, status, date_insert
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'db_name', 'VARCHAR(255)'),
    (2, 'status',  'INTEGER')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'fdw' AND t.target_table = 'cat_databases'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

--    fdw.cat_versions quedará con: id, ip_server, port, version, date_insert
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'version', 'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'fdw' AND t.target_table = 'cat_versions'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- 4. Crear físicamente las tablas maestras en fdw y sus 13 particiones en prttb
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'fdw', p_target_table => 'cat_databases', p_verbose => TRUE);
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'fdw', p_target_table => 'cat_versions',  p_verbose => TRUE);

-- Índices particionados esbeltos para búsqueda instantánea del día (Sin basura redundante)
CREATE INDEX IF NOT EXISTS idx_fdw_cat_databases_lookup
ON fdw.cat_databases (ip_server, port, db_name, status, date_insert DESC);

CREATE INDEX IF NOT EXISTS idx_fdw_cat_versions_lookup
ON fdw.cat_versions (ip_server, port, date_insert DESC);

-- 5. Registrar tus 4 consultas exactas para POSTGRESQL y SQLSERVER en fdw.cat_queries
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec, fetch_batch_size, min_version, max_version, description
)
VALUES
    -- PostgreSQL: Bases de datos y Versión
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_databases'),
        'cat_databases',
        'select datname as db_name, 1 as status from pg_database where not datname in(''template0'',''template1'')',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta las bases de datos y estatus en PostgreSQL excluyendo templates'
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_versions'),
        'cat_versions',
        'select setting as version from pg_settings where name = ''server_version''',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta server_version desde pg_settings en PostgreSQL'
    ),
    -- SQL Server: Bases de datos y Versión
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_databases'),
        'cat_databases',
        'select name as db_name, case when state_desc = ''ONLINE'' then 1 else 0 end as status from sys.databases',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta las bases de datos y estatus ONLINE/OFFLINE en SQL Server'
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_versions'),
        'cat_versions',
        'select cast(serverproperty(''productversion'') as varchar) as version',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta productversion mediante SERVERPROPERTY en SQL Server'
    )
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;




/* =========================================================================================
   NOMBRE      : fdw.fn_trg_sync_server_version
   ¿QUÉ HACE?  : Función disparadora (Trigger) que mantiene actualizada automáticamente la columna
                 server_version en fdw.cat_servers cada vez que se inserta una versión recién
                 descubierta en fdw.cat_versions.
   ¿QUÉ RETORNA?:
                 Retorna NULL (Trigger AFTER INSERT FOR EACH ROW).
   FUNCIONAMIENTO:
                 Limpia la cadena de versión recién insertada (extrayendo solo números y puntos)
                 y actualiza fdw.cat_servers si el valor cambió respecto al almacenado.

   PARÁMETROS  :
   - No recibe parámetros directos (utiliza el registro automático NEW del trigger).
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.fn_trg_sync_server_version()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    v_clean_version VARCHAR(50);
BEGIN
    -- Extraer versión numérica limpia (ej. '15.0.4510.2' o '17.4' desde cadenas completas)
    v_clean_version := NULLIF(substring(NEW.version FROM '([0-9]+(?:\.[0-9]+)*)'), '');

    IF v_clean_version IS NOT NULL THEN
        UPDATE fdw.cat_servers
        SET server_version = v_clean_version
        WHERE ip_server = NEW.ip_server
          AND port      = NEW.port
          AND server_version IS DISTINCT FROM v_clean_version;
    END IF;

    RETURN NULL;
END;
$$;


REVOKE EXECUTE ON FUNCTION fdw.fn_trg_sync_server_version() FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_trg_sync_server_version() IS
'¿QUÉ HACE?: Trigger que sincroniza automáticamente fdw.cat_servers.server_version cada vez que se inserta un registro en fdw.cat_versions.
¿QUÉ RETORNA?: Retorna NULL (función TRIGGER AFTER INSERT).
FUNCIONAMIENTO: Extrae la versión numérica limpia de NEW.version y actualiza cat_servers si es distinta.
PARÁMETROS: Ninguno (usa el contexto NEW del trigger).';

-- DROP TRIGGER IF EXISTS trg_sync_cat_servers_version ON fdw.cat_versions;
CREATE TRIGGER trg_sync_cat_servers_version
AFTER INSERT ON fdw.cat_versions
FOR EACH ROW
EXECUTE FUNCTION fdw.fn_trg_sync_server_version();



COMMIT;





 