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

CREATE EXTENSION IF NOT EXISTS dblink        WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS tds_fdw       WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS pgcrypto      WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS pg_background WITH SCHEMA fdw;



-- =========================================================================================
-- [DOMINIO 2]: TOPOLOGÍA Y RADAR
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_dbms (
    id_dbms      SERIAL PRIMARY KEY,
    name         VARCHAR(50) UNIQUE NOT NULL,
    is_supported BOOLEAN NOT NULL DEFAULT TRUE,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO fdw.cat_dbms (name, is_supported) VALUES 
    ('POSTGRESQL', TRUE),
    ('SQLSERVER',  TRUE),
    ('MYSQL',      FALSE),
    ('ORACLE',     FALSE)
ON CONFLICT (name) DO UPDATE 
SET is_supported = EXCLUDED.is_supported;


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
    ip_server      INET NOT NULL,
    port           INT NOT NULL CHECK (port BETWEEN 1 AND 65535),
    default_db     VARCHAR(100) DEFAULT 'postgres',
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
    ip_server      INET          NOT NULL,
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
    ip_server      INET          NOT NULL,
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
   NOMBRE      : fdw.pg_tcpcheck
   ¿QUÉ HACE?  : Comprueba a nivel de red (TCP) si uno o varios servidores remotos tienen su
                 puerto abierto y están respondiendo antes de intentar conectarse por SQL.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA con 4 columnas por cada servidor evaluado:
                 • ip (INET): Dirección IP del servidor probado.
                 • port (INTEGER): Puerto TCP evaluado.
                 • status_connect (BOOLEAN): TRUE si el puerto respondió, FALSE si falló o agotó tiempo.
                 • latency_ms (NUMERIC): Tiempo de respuesta de red en milisegundos.
   FUNCIONAMIENTO:
                 Ejecuta una prueba rápida de socket TCP desde el sistema operativo (/dev/tcp)
                 contra cada dirección IP y puerto indicado dentro de la lista, respetando el
                 tiempo máximo de espera configurado.

   PARÁMETROS  :
   - p_targets (TEXT | Obligatorio):
       Lista de servidores a probar separados por coma (ej. '10.0.0.1:5432,10.0.0.2:1433').
       Si algún servidor no incluye puerto, usará el valor de p_default_port.

   - p_default_port (INTEGER | Default: 5432):
       Puerto TCP que se usará por defecto para los destinos que no especifiquen puerto en p_targets.

   - p_timeout (INTEGER | Default: 2):
       Tiempo máximo en segundos que esperará la prueba antes de dar el puerto por cerrado
       o inalcanzable (rango permitido: 1 a 30 segundos).

   - p_log_level (TEXT | Default: 'notice'):
       Nivel de mensajes en consola durante la prueba ('debug5'..'debug1', 'log', 'notice',
       'warning' o 'error'). Usa 'error' cuando se invoca desde procesos silenciosos.
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.pg_tcpcheck(
    p_targets      TEXT,
    p_default_port INTEGER DEFAULT 5432,
    p_timeout      INTEGER DEFAULT 2,
    p_log_level    TEXT    DEFAULT 'notice'
)
RETURNS TABLE (
    ip             INET,
    port           INTEGER,
    status_connect BOOLEAN,
    latency_ms     NUMERIC(10,2)
)
LANGUAGE plpgsql
SET search_path = pg_temp, fdw, pg_catalog
SECURITY DEFINER
AS $$
DECLARE
    v_target_item TEXT;
    v_raw_host    TEXT;
    v_raw_port    TEXT;
    v_shell_cmd   TEXT;
    v_success     INTEGER;
    v_t0          TIMESTAMPTZ;
BEGIN
    -- 1. Validar nivel de log permitido y timeout seguro
    IF LOWER(p_log_level) NOT IN ('debug5', 'debug4', 'debug3', 'debug2', 'debug1', 'log', 'notice', 'warning', 'error') THEN
        RAISE EXCEPTION 'Nivel de log "%" no válido. Use: debug5..1, log, notice, warning o error.', p_log_level;
    END IF;

    IF p_timeout IS NULL OR p_timeout < 1 OR p_timeout > 30 THEN
        RAISE EXCEPTION 'Timeout TCP inválido (%). Debe estar entre 1 y 30 segundos.', p_timeout;
    END IF;

    -- 2. Aplicar configuración de log localmente para esta función
    PERFORM pg_catalog.set_config('client_min_messages', LOWER(p_log_level), true);

    -- 3. Crear tabla temporal en pg_temp (Silenciamos cualquier aviso de creación con 'error')
    PERFORM pg_catalog.set_config('client_min_messages', 'error', true);
    DROP TABLE IF EXISTS pg_temp.tmp_tcp_check_result;
    CREATE TEMP TABLE pg_temp.tmp_tcp_check_result (res INTEGER);
    PERFORM pg_catalog.set_config('client_min_messages', LOWER(p_log_level), true);

    -- 4. Procesar targets
    FOR v_target_item IN 
        SELECT unnest(string_to_array(replace(p_targets, ' ', ''), ','))
    LOOP
        v_raw_host := NULL;
        v_raw_port := NULL;

        IF v_target_item ~ ':' THEN
            v_raw_host := split_part(v_target_item, ':', 1);
            v_raw_port := split_part(v_target_item, ':', 2);
        ELSE
            v_raw_host := v_target_item;
            v_raw_port := p_default_port::TEXT;
        END IF;

        -- Validación estricta de IP/Puerto (previene inyección en bash)
        BEGIN
            ip   := v_raw_host::INET;
            port := v_raw_port::INTEGER;
            IF port < 1 OR port > 65535 THEN
                RAISE EXCEPTION 'Puerto fuera de rango';
            END IF;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Formato inválido omitido: %', v_target_item;
            CONTINUE;
        END;

        v_shell_cmd := FORMAT(
            'if timeout %s bash -c "echo > /dev/tcp/%s/%s" 2>/dev/null; then echo 1; else echo 0; fi',
            p_timeout,
            host(ip),
            port
        );

        TRUNCATE pg_temp.tmp_tcp_check_result;
        v_t0 := clock_timestamp();
        
        BEGIN
            EXECUTE FORMAT('COPY pg_temp.tmp_tcp_check_result FROM PROGRAM $__$ %s $__$ WITH (DELIMITER ''^'');', v_shell_cmd);
            SELECT res INTO v_success FROM pg_temp.tmp_tcp_check_result LIMIT 1;
            status_connect := (COALESCE(v_success, 0) = 1);
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Error ejecutando sonda TCP en %:% -> %', host(ip), port, SQLERRM;
            status_connect := FALSE;
        END;

        latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

        RETURN NEXT;
    END LOOP;

    DROP TABLE IF EXISTS pg_temp.tmp_tcp_check_result;
    RETURN;
END;
$$;

REVOKE ALL ON FUNCTION fdw.pg_tcpcheck(TEXT, INTEGER, INTEGER, TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.pg_tcpcheck(TEXT, INTEGER, INTEGER, TEXT) IS
'¿QUÉ HACE?: Comprueba a nivel de red (TCP) si uno o varios servidores tienen su puerto abierto y respondiendo.
¿QUÉ RETORNA?: Retorna una TABLA con 4 columnas por destino (ip, port, status_connect, latency_ms).
FUNCIONAMIENTO: Lanza una prueba de socket TCP desde el sistema operativo (/dev/tcp) contra cada IP:puerto y mide su latencia.
PARÁMETROS:
- p_targets (TEXT, obligatorio): Lista de IPs o IP:puerto separados por coma.
- p_default_port (INTEGER, default 5432): Puerto TCP por defecto si un destino en p_targets no lo especifica.
- p_timeout (INTEGER, default 2): Tiempo límite de espera en segundos (1 a 30).
- p_log_level (TEXT, default notice): Nivel de mensajes en consola (notice, warning, error, etc.).';






/* =========================================================================================
   NOMBRE      : fdw.fn_provision_target_table
   ¿QUÉ HACE?  : Crea físicamente en PostgreSQL la tabla destino donde se guardarán los datos
                 recolectados, configurando automáticamente su particionamiento mensual/diario
                 (en el esquema prttb) y su tabla de fotografía vigente si aplica.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA de 1 fila con 4 columnas de resultado:
                 • status (SMALLINT): 1 = Éxito, 0 = Error, -1 = Cancelado.
                 • is_partitioned (BOOLEAN): TRUE si la tabla quedó particionada, FALSE si es normal.
                 • ddl_executed (TEXT): Código SQL (CREATE SCHEMA / CREATE TABLE) que se ejecutó.
                 • message (TEXT): Mensaje descriptivo del resultado de la creación.
   FUNCIONAMIENTO:
                 Lee la definición de columnas en fdw.cat_target_columns, crea el esquema y la
                 tabla física (o his_<tabla> si keep_latest_snapshot = TRUE), registra la política
                 en prttb, pre-crea las particiones futuras y crea la tabla vigente con su índice.

   PARÁMETROS  :
   - p_id_target_table (INT | Default: NULL):
       ID de la tabla en fdw.cat_target_tables. Si es NULL, debes indicar p_target_schema y
       p_target_table.

   - p_target_schema (VARCHAR | Default: NULL):
       Nombre del esquema destino (ej. 'mssql' o 'psql') cuando no se pasa p_id_target_table.

   - p_target_table (VARCHAR | Default: NULL):
       Nombre de la tabla destino cuando no se pasa p_id_target_table.

   - p_is_partitioned (BOOLEAN | Default: NULL):
       Permite forzar si la tabla será particionada o no.
       • NULL = Usa el valor guardado en fdw.cat_target_tables.is_partitioned.
       • TRUE / FALSE = Sobrescribe y actualiza la configuración de particionamiento.

   - p_part_interval (prttb.partition_interval | Default: NULL):
       Frecuencia de las particiones ('DAILY', 'MONTHLY', 'YEARLY').
       • NULL = Toma el valor configurado en fdw.config (default_part_interval).

   - p_retention_period (INTERVAL | Default: NULL):
       Tiempo que se conservarán las particiones históricas antes de purgarlas (ej. '3 mons').
       • NULL = Toma el valor configurado en fdw.config (default_retention_period).

   - p_pre_create_amount (INT | Default: NULL):
       Cantidad de particiones futuras que se dejarán creadas por adelantado.
       • NULL = Toma el valor configurado en fdw.config (default_pre_create_amount).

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
    v_create_latest_sql     TEXT;
    v_policy_msg            TEXT := '';
    v_full_ddl_log          TEXT := '';
BEGIN
    IF p_id_target_table IS NULL AND (NULLIF(trim(p_target_schema), '') IS NULL OR NULLIF(trim(p_target_table), '') IS NULL) THEN
        RETURN QUERY SELECT 0::SMALLINT, NULL::BOOLEAN, NULL::TEXT,
            'CRITICAL [VALIDACIÓN]: Debe proporcionar p_id_target_table o la pareja (p_target_schema, p_target_table).'::TEXT;
        RETURN;
    END IF;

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
E'    ip_server INET NOT NULL,\n' ||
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

        -- Crear particiones hijas directamente bajo estándar homologado: prttb.<target_schema>_<ingest_table>_<periodo>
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
E'    ip_server INET NOT NULL,\n' ||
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
'¿QUÉ HACE?: Crea físicamente la tabla destino (histórica particionada en prttb y/o tabla de foto vigente) a partir de su definición en el catálogo.
¿QUÉ RETORNA?: Retorna una TABLA de 1 fila con 4 columnas (status, is_partitioned, ddl_executed, message).
FUNCIONAMIENTO: Construye el DDL desde cat_target_tables y cat_target_columns, registra la política en prttb y pre-crea las particiones futuras.
PARÁMETROS:
- p_id_target_table (INT, default NULL): ID en fdw.cat_target_tables (opcional si se pasa esquema y tabla).
- p_target_schema (VARCHAR, default NULL): Nombre del esquema destino (ej. mssql, psql).
- p_target_table (VARCHAR, default NULL): Nombre de la tabla destino.
- p_is_partitioned (BOOLEAN, default NULL): NULL = Usa lo definido en cat_target_tables | TRUE/FALSE = Fuerza particionamiento.
- p_part_interval (prttb.partition_interval, default NULL): Intervalo de partición (DAILY, MONTHLY, YEARLY); NULL usa fdw.config.
- p_retention_period (INTERVAL, default NULL): Tiempo de retención (ej. 3 mons); NULL usa fdw.config.
- p_pre_create_amount (INT, default NULL): Particiones futuras a pre-crear; NULL usa fdw.config.
- p_verbose (BOOLEAN, default FALSE): Modo detallado.';





/* =========================================================================================
   NOMBRE      : fdw.fn_convert_versions
   ¿QUÉ HACE?  : Convierte una versión de texto de PostgreSQL o SQL Server (ej. '15.0.4510.2'
                 o '17.4') en un número entero grande (BIGINT) para poder comparar fácilmente
                 si la versión de un servidor es mayor o menor que otra.
   ¿QUÉ RETORNA?:
                 Retorna un número escalar de tipo BIGINT normalizado (por ejemplo: '15.0.4510.2'
                 en MSSQL se convierte a 15000004510002).
   FUNCIONAMIENTO:
                 Separa los segmentos numéricos de la versión por puntos (.) y rellena cada
                 segmento con ceros a la izquierda con ancho fijo según el motor ('PSQL' o 'MSSQL').

   PARÁMETROS  :
   - p_rdbms (TEXT | Obligatorio):
       Código del motor de base de datos. Valores permitidos: 'PSQL', 'psql', 'MSSQL' o 'mssql'.

   - p_version (TEXT | Default: '0'):
       Cadena numérica de versión a convertir (ej. '16.2', '15.0.2000.5'). Solo acepta números
       y puntos.
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.fn_convert_versions(
    p_rdbms   TEXT,
    p_version TEXT DEFAULT '0'
)
RETURNS BIGINT
LANGUAGE plpgsql
IMMUTABLE
STRICT
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_version     VARCHAR := coalesce(NULLIF(trim(p_version), ''), '0');
    v_version_int BIGINT;
BEGIN
    IF p_rdbms NOT IN ('PSQL', 'psql', 'MSSQL', 'mssql') OR p_rdbms IS NULL THEN
        RAISE EXCEPTION 'Favor de colocar el RDBMS validos , Ejemplos: (PSQL,MSSQL)';
    END IF;

    IF v_version !~ '^[0-9.]+$' THEN
        RAISE EXCEPTION 'Valor ingresado invalido (%), solo numeros enteros o con decimales', v_version;
    END IF;

    IF p_rdbms IN ('PSQL', 'psql') THEN
        IF (length(regexp_replace(v_version, '[^\.]', '', 'g'))) = 1 THEN
            SELECT coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
                   || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 4, '0'::text)
            INTO v_version_int;
        ELSE
            SELECT (
                coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
                || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 2, '0'::text)
                || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 3), ''), '0'), 2, '0'::text)
            )
            INTO v_version_int;
        END IF;
    ELSIF p_rdbms IN ('MSSQL', 'mssql') THEN
        SELECT (
            coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 3, '0'::text)
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 3), ''), '0'), 6, '0'::text)
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 4), ''), '0'), 3, '0'::text)
        )
        INTO v_version_int;
    END IF;

    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_convert_versions(TEXT, TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_convert_versions(TEXT, TEXT) IS
'¿QUÉ HACE?: Convierte una versión en texto de PostgreSQL o SQL Server en un número entero (BIGINT) comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT con la versión normalizada.
FUNCIONAMIENTO: Divide la versión por puntos y rellena cada segmento con ceros a la izquierda según las reglas de PSQL o MSSQL.
PARÁMETROS:
- p_rdbms (TEXT, obligatorio): Motor de base de datos (PSQL o MSSQL).
- p_version (TEXT, default 0): Texto de la versión a normalizar (ej. 16.4 o 15.0.4510.2).';

-- select fdw.fn_convert_versions('PSQL','1');
-- select fdw.fn_convert_versions('MSSQL','1');


 


/* =========================================================================================
   NOMBRE      : fdw.sp_execute_remote_query
   ¿QUÉ HACE?  : Ejecuta una consulta registrada en el catálogo contra un servidor remoto
                 (PostgreSQL o SQL Server) e inserta los resultados obtenidos directamente
                 en su tabla destino local, registrando todo en la bitácora de auditoría.
   ¿QUÉ RETORNA?:
                 No retorna tabla ni valor (es un PROCEDIMIENTO). Guarda los datos en la tabla
                 destino, registra cada ejecución/lote en fdw.log_exec_query y muestra mensajes
                 de avance en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Valida servidor, credencial, versión y base de datos; descifra la contraseña en
                 memoria RAM; se conecta vía dblink (PostgreSQL) o tds_fdw (SQL Server) en modo
                 directo o paginado por lotes con COMMIT por lote, y limpia los objetos temporales.

   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor destino en fdw.cat_servers.

   - p_id_query (INT | Obligatorio):
       ID de la consulta a ejecutar en fdw.cat_queries.

   - p_db_name (VARCHAR | Default: NULL):
       Nombre de la base de datos donde correrá la consulta.
       • NULL = Usa la base de datos por defecto del servidor (cat_servers.default_db) o
                cuando la query es de nivel SERVER.
       • '<nombre_bd>' = Ejecuta la consulta en esa base de datos específica (para queries
                         de nivel DATABASE).

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra para descifrar la contraseña del servidor.
       • NULL = Lee automáticamente la variable de sesión SET fdw.vault_key.

   - p_verbose (BOOLEAN | Default: FALSE):
       Controla los mensajes en pantalla.
       • TRUE  = Imprime paso a paso el avance, lotes y errores mediante RAISE NOTICE.
       • FALSE = Ejecución silenciosa (usado por los workers en segundo plano).

   - p_task_id (BIGINT | Default: NULL):
       ID de tarea asignado por el orquestador (fdw.job_tasks.task_id) para enlazar los logs.
       • NULL = Se deja en NULL cuando ejecutas el procedimiento manualmente en consola.
========================================================================================= */

CREATE OR REPLACE PROCEDURE fdw.sp_execute_remote_query(
    IN p_id_server INT,
    IN p_id_query  INT,
    IN p_db_name   VARCHAR DEFAULT NULL,   -- NULL = usa default_db (ej. postgres / master)
    IN p_vault_key TEXT    DEFAULT NULL,   -- Si es NULL lee current_setting('fdw.vault_key', true)
    IN p_verbose   BOOLEAN DEFAULT FALSE,  -- TRUE = Imprime progreso detallado en terminal vía RAISE NOTICE
    IN p_task_id   BIGINT  DEFAULT NULL    -- ID único de tarea del orquestador (NULL en ejecución manual)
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

    -- Identificadores de corrida sin secuencias externas
    v_batch_group_id    BIGINT;
    v_fetch_seq         INT := 0;
    v_rows_batch        BIGINT := 0;
    v_total_rows_term   BIGINT := 0;
    v_is_last           BOOLEAN := FALSE;
    v_batch_start       TIMESTAMPTZ;
    v_err_msg           TEXT;

    -- Normalización de versiones con fdw.fn_convert_versions
    v_rdbms_code        TEXT;
    v_srv_ver_big       BIGINT;
    v_min_ver_big       BIGINT;
    v_max_ver_big       BIGINT;
    v_srv_major_num     NUMERIC(6,2);

    -- Metadatos dinámicos de columnas
    v_insert_cols       TEXT;
    v_typed_cols_def    TEXT;
    v_clean_query       TEXT;
    v_debug_sql         TEXT;
    v_exec_sql          TEXT;

    -- Variables específicas PostgreSQL (dblink)
    v_conninfo          TEXT;
    v_conninfo_masked   TEXT;
    v_remote_header     TEXT;
    v_conn_name         TEXT;
    v_cursor_name       TEXT;

    -- Variables específicas SQL Server (tds_fdw)
    v_srv_md5           TEXT;
    v_ftbl_md5          TEXT;
    v_page_query        TEXT;
    v_offset_rows       BIGINT := 0;
    v_last_key_val      TEXT   := NULL;
    v_next_key_val      TEXT   := NULL;
    v_has_keyset        BOOLEAN := FALSE;
BEGIN
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    IF p_verbose THEN
        RAISE NOTICE '[VANGUARD] Iniciando ejecución -> id_server=% | id_query=% | db_override=% | task_id=%',
            p_id_server, p_id_query, COALESCE(p_db_name, '<DEFAULT>'), COALESCE(p_task_id::TEXT, 'MANUAL');
    END IF;

    -- 1. Validar Servidor, DBMS y Credencial
    SELECT s.id_server, s.ip_server, host(s.ip_server) AS ip_text, s.port,
           COALESCE(NULLIF(trim(s.default_db), ''), CASE WHEN upper(d.name) = 'SQLSERVER' THEN 'master' ELSE 'postgres' END) AS default_db,
           COALESCE(
               (SELECT substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)')
                FROM fdw.cat_versions v
                WHERE v.ip_server = s.ip_server
                  AND v.port      = s.port
                ORDER BY v.date_insert DESC LIMIT 1),
               NULLIF(substring(s.server_version FROM '([0-9]+(?:\.[0-9]+)*)'), ''),
               CASE WHEN upper(d.name) = 'SQLSERVER' THEN '15.0' ELSE '10.0' END
           ) AS server_version_raw,
           s.custom_params, upper(d.name) AS dbms_name, d.is_supported,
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

    IF NOT v_srv.is_supported OR v_srv.dbms_name NOT IN ('POSTGRESQL', 'SQLSERVER') THEN
        RAISE WARNING 'CRITICAL [DBMS]: Motor % no soportado o deshabilitado.', v_srv.dbms_name;
        RETURN;
    END IF;

    -- 2. Validar Query y Tabla Destino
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

    -- Validación de compatibilidad de versiones usando fdw.fn_convert_versions
    v_rdbms_code    := CASE WHEN v_srv.dbms_name = 'SQLSERVER' THEN 'MSSQL' ELSE 'PSQL' END;
    v_srv_ver_big   := fdw.fn_convert_versions(v_rdbms_code, v_srv.server_version_raw);
    v_min_ver_big   := fdw.fn_convert_versions(v_rdbms_code, v_qry.min_version);
    v_max_ver_big   := fdw.fn_convert_versions(v_rdbms_code, v_qry.max_version);
    v_srv_major_num := COALESCE(substring(v_srv.server_version_raw FROM '^([0-9]+(?:\.[0-9]+)?)'), '10.00')::NUMERIC(6,2);

    IF v_qry.query_name NOT IN ('cat_versions', 'cat_databases')
       AND (v_srv_ver_big < v_min_ver_big OR v_srv_ver_big > v_max_ver_big) THEN
        RAISE WARNING 'CRITICAL [VERSIÓN]: La query "%" requiere [% - %] (norm: % - %), servidor % tiene % (norm: %).',
            v_qry.query_name, v_qry.min_version, v_qry.max_version, v_min_ver_big, v_max_ver_big,
            p_id_server, v_srv.server_version_raw, v_srv_ver_big;
        RETURN;
    END IF;

    -- 3. Resolver Base de Datos Destino (Soporta inventario de hoy o fallback al último inventario conocido con status=1)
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

    -- 4. Construir Lista de Columnas
    SELECT string_agg(format('%I', c.column_name), ', ' ORDER BY c.column_order),
           string_agg(format('    %I %s', c.column_name, c.data_type), E',\n' ORDER BY c.column_order)
    INTO v_insert_cols, v_typed_cols_def
    FROM fdw.cat_target_columns c
    WHERE c.id_target_table = v_qry.id_target_table;

    IF v_insert_cols IS NULL THEN
        RAISE WARNING 'CRITICAL [METADATOS]: La tabla destino %.% no tiene columnas en fdw.cat_target_columns.', v_qry.target_schema, v_qry.target_table;
        RETURN;
    END IF;

    -- 5. Cargar Configuración Global y Calcular Válvula de Retardo Efectiva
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

    -- 6. Descifrar Contraseña en Memoria Privada RAM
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
        RAISE NOTICE '[VANGUARD] Objetivo validado -> Motor=% | Host=%:% | BD=% | Versión=% (norm: %) | Ingesta=%.% | BatchSize=% | Delay=%ms',
            v_srv.dbms_name, v_srv.ip_text, v_srv.port, v_db_name, v_srv.server_version_raw, v_srv_ver_big,
            v_qry.target_schema, v_ingest_table, v_qry.fetch_batch_size, v_eff_delay_ms;
    END IF;

    -- =====================================================================================
    -- RAMA A: POSTGRESQL (dblink con COMMIT real por lote y query_exec forense completo)
    -- =====================================================================================
    IF v_srv.dbms_name = 'POSTGRESQL' THEN
        v_conninfo := format(
            'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
            fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(v_db_name), v_srv.port,
            fdw.fn_escape_conninfo_val(v_srv.ip_text), fdw.fn_escape_conninfo_val(v_srv.auth_user),
            fdw.fn_escape_conninfo_val(v_plain_password), fdw.fn_escape_conninfo_val(v_sslmode), v_conn_timeout
        );

        v_conninfo_masked := format(
            'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
            fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(v_db_name), v_srv.port,
            fdw.fn_escape_conninfo_val(v_srv.ip_text), fdw.fn_escape_conninfo_val(v_srv.auth_user),
            fdw.fn_escape_conninfo_val('*********'), fdw.fn_escape_conninfo_val(v_sslmode), v_conn_timeout
        );

        v_remote_header := format('SET statement_timeout = %s; SET client_encoding = %L;', v_stmt_timeout, v_client_encoding);
        IF v_srv_major_num >= 10.00 THEN
            v_remote_header := v_remote_header || format(' SET lock_timeout = %s;', v_lock_timeout);
        END IF;

        IF v_qry.fetch_batch_size > 0 THEN
            v_conn_name   := format('conn_s%s_q%s_p%s', v_srv.id_server, v_qry.id_query, pg_backend_pid());
            v_cursor_name := format('cur_s%s_q%s_p%s',  v_srv.id_server, v_qry.id_query, pg_backend_pid());

            v_debug_sql := format($sql$
-- [PG CURSOR DEBUG | Batch=%s | Delay=%sms]
SELECT fdw.dblink_connect(%L, %L);
SELECT fdw.dblink_exec(%L, %L);
SELECT fdw.dblink_open(%L, %L, %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, t.*
FROM fdw.dblink_fetch(%L, %L, %s) AS t (
%s
);
            $sql$,
                v_qry.fetch_batch_size, v_eff_delay_ms,
                v_conn_name, v_conninfo_masked,
                v_conn_name, v_remote_header,
                v_conn_name, v_cursor_name, v_clean_query,
                v_qry.target_schema, v_ingest_table, v_insert_cols,
                v_srv.ip_text, v_srv.port,
                v_conn_name, v_cursor_name, v_qry.fetch_batch_size,
                v_typed_cols_def
            );

            IF p_verbose THEN
                RAISE NOTICE '[PG-CURSOR] Abriendo conexión "%" y cursor "%" (group_id=%)...', v_conn_name, v_cursor_name, v_batch_group_id;
            END IF;

            BEGIN
                IF v_conn_name = ANY(COALESCE(fdw.dblink_get_connections(), ARRAY[]::TEXT[])) THEN
                    PERFORM fdw.dblink_disconnect(v_conn_name);
                END IF;
                PERFORM fdw.dblink_connect(v_conn_name, v_conninfo);
                PERFORM fdw.dblink_exec(v_conn_name, v_remote_header);
                PERFORM fdw.dblink_open(v_conn_name, v_cursor_name, v_clean_query);
            EXCEPTION WHEN OTHERS THEN
                v_err_msg := SQLERRM;
                IF p_verbose THEN
                    RAISE WARNING '[PG-CURSOR] Error al conectar/abrir cursor: %', v_err_msg;
                END IF;
                IF v_conn_name = ANY(COALESCE(fdw.dblink_get_connections(), ARRAY[]::TEXT[])) THEN
                    BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (p_task_id, v_batch_group_id, 1, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
                COMMIT;
                RETURN;
            END;

            LOOP
                v_fetch_seq   := v_fetch_seq + 1;
                v_batch_start := clock_timestamp();
                v_rows_batch  := 0;

                v_exec_sql := format($sql$
                    INSERT INTO %I.%I (ip_server, port, %s)
                    SELECT %L::INET, %s::INT, t.*
                    FROM fdw.dblink_fetch(%L, %L, %s) AS t (
%s
                    );
                $sql$,
                    v_qry.target_schema, v_ingest_table, v_insert_cols,
                    v_srv.ip_text, v_srv.port,
                    v_conn_name, v_cursor_name, v_qry.fetch_batch_size,
                    v_typed_cols_def
                );

                BEGIN
                    EXECUTE v_exec_sql;
                    GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                    v_total_rows_term := v_total_rows_term + v_rows_batch;
                    v_is_last := (v_rows_batch < v_qry.fetch_batch_size);

                    INSERT INTO fdw.log_exec_query (
                        task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                        status, rows_affected, error_msg, query_exec, start_time
                    ) VALUES (
                        p_task_id, v_batch_group_id, v_fetch_seq, v_is_last, p_id_server, p_id_query, v_db_name,
                        'OK', v_rows_batch, NULL, NULL, v_batch_start
                    );
                EXCEPTION
                    WHEN QUERY_CANCELED THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[PG-CURSOR] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        INSERT INTO fdw.log_exec_query (
                            task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                            status, rows_affected, error_msg, query_exec, start_time
                        ) VALUES (
                            p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name,
                            'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start
                        );
                        COMMIT;
                        RETURN;
                    WHEN OTHERS THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[PG-CURSOR] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        INSERT INTO fdw.log_exec_query (
                            task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                            status, rows_affected, error_msg, query_exec, start_time
                        ) VALUES (
                            p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name,
                            'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start
                        );
                        COMMIT;
                        RETURN;
                END;

                COMMIT;

                IF p_verbose THEN
                    RAISE NOTICE '[PG-CURSOR] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                        v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
                END IF;

                EXIT WHEN v_is_last;

                IF v_eff_delay_ms > 0 THEN
                    IF p_verbose THEN
                        RAISE NOTICE '[PG-CURSOR] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                    END IF;
                    PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
                END IF;
            END LOOP;

            BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
            BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;

            IF p_verbose THEN
                RAISE NOTICE '[PG-CURSOR] Finalizado con éxito -> Total lotes=% | Total filas=%', v_fetch_seq, v_total_rows_term;
            END IF;
            RETURN;

        ELSE
            v_batch_start := clock_timestamp();
            v_debug_sql   := format($sql$
INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, t.*
FROM fdw.dblink(%L, %L) AS t (
%s
);
            $sql$,
                v_qry.target_schema, v_ingest_table, v_insert_cols,
                v_srv.ip_text, v_srv.port,
                v_conninfo_masked, v_remote_header || E'\n' || v_clean_query,
                v_typed_cols_def
            );

            v_exec_sql := format($sql$
                INSERT INTO %I.%I (ip_server, port, %s)
                SELECT %L::INET, %s::INT, t.*
                FROM fdw.dblink(%L, %L) AS t (
%s
                );
            $sql$,
                v_qry.target_schema, v_ingest_table, v_insert_cols,
                v_srv.ip_text, v_srv.port,
                v_conninfo, v_remote_header || E'\n' || v_clean_query,
                v_typed_cols_def
            );

            IF p_verbose THEN
                RAISE NOTICE '[PG-DIRECT] Ejecutando extracción directa (Single-Shot)...';
            END IF;

            BEGIN
                EXECUTE v_exec_sql;
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

                INSERT INTO fdw.log_exec_query (
                    task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                    status, rows_affected, error_msg, query_exec, start_time
                ) VALUES (
                    p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name,
                    'OK', v_rows_batch, NULL, NULL, v_batch_start
                );

                IF p_verbose THEN
                    RAISE NOTICE '[PG-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
                END IF;
            EXCEPTION
                WHEN QUERY_CANCELED THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[PG-DIRECT] Cancelado: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[PG-DIRECT] Error: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            END;

            COMMIT;
            RETURN;
        END IF;
    END IF;

    -- =====================================================================================
    -- RAMA B: SQL SERVER (tds_fdw con Paginación Remota + query_exec forense completo)
    -- =====================================================================================
    IF v_srv.dbms_name = 'SQLSERVER' THEN
        v_srv_md5    := md5(format('SRV|%s|%s|%s|%s|%s|%s',  v_srv.id_server, v_qry.id_query, v_db_name, pg_backend_pid(), clock_timestamp(), random()));
        v_ftbl_md5   := md5(format('FTBL|%s|%s|%s|%s|%s|%s', v_srv.id_server, v_qry.id_query, v_db_name, pg_backend_pid(), clock_timestamp(), random()));
        v_has_keyset := (v_qry.pagination_column IS NOT NULL);
        v_page_query := v_clean_query;

        v_debug_sql := format($sql$
-- ##### Creando el servidor  #####        
CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8');

-- ##### MAPEAR EL USUARIO ##### 
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password '*********');

-- ##### habilitar detalles los errores ##### 
ALTER SERVER  %I OPTIONS (ADD msg_handler 'notice');
-- ALTER SERVER  %I OPTIONS (DROP msg_handler);

-- ##### Creando la tabla ##### 
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (row_estimate_method 'execute', query %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, * FROM "fdw".%I;

-- ##### Borrando los registros #####
-- DROP FOREIGN TABLE "fdw".%I;
-- DROP USER MAPPING FOR postgres SERVER  %I;
-- DROP SERVER %I;
        $sql$,
            v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, v_db_name, v_tds_version,
            v_user_mapping, v_srv_md5, v_srv.auth_user,
            v_srv_md5, v_srv_md5,
            v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query,
            v_qry.target_schema, v_ingest_table, v_insert_cols,
            v_srv.ip_text, v_srv.port, v_ftbl_md5, v_ftbl_md5, v_srv_md5, v_srv_md5
        );

        IF p_verbose THEN
            RAISE NOTICE '[MSSQL-TDS] Creando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
        END IF;

        BEGIN
            EXECUTE format($sql$
                CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (
                    servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8'
                );
            $sql$, v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, v_db_name, v_tds_version);

            EXECUTE format($sql$
                CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);
            $sql$, v_user_mapping, v_srv_md5, v_srv.auth_user, v_plain_password);

            EXECUTE format($sql$
                CREATE FOREIGN TABLE "fdw".%I (
%s
                ) SERVER %I OPTIONS (
                    row_estimate_method 'execute',
                    query %L
                );
            $sql$, v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query);
        EXCEPTION WHEN OTHERS THEN
            v_err_msg := SQLERRM;
            IF p_verbose THEN
                RAISE WARNING '[MSSQL-TDS] Error creando objetos efímeros: %', v_err_msg;
            END IF;
            BEGIN EXECUTE format('DROP FOREIGN TABLE IF EXISTS "fdw".%I', v_ftbl_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            BEGIN EXECUTE format('DROP USER MAPPING IF EXISTS FOR %I SERVER %I', v_user_mapping, v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (p_task_id, CASE WHEN v_qry.fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_qry.fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
        END;

        COMMIT;

        IF v_qry.fetch_batch_size > 0 THEN
            IF p_verbose THEN
                RAISE NOTICE '[MSSQL-PAGED] Iniciando paginación remota -> Estrategia=% | group_id=%',
                    CASE WHEN v_has_keyset THEN 'KEYSET (' || v_qry.pagination_column || ')' ELSE 'OFFSET/FETCH' END,
                    v_batch_group_id;
            END IF;

            LOOP
                v_fetch_seq   := v_fetch_seq + 1;
                v_batch_start := clock_timestamp();
                v_rows_batch  := 0;

                IF v_has_keyset THEN
                    IF v_last_key_val IS NULL THEN
                        v_page_query := format(
                            E'SELECT TOP (%s) _sub.* FROM (\n%s\n) AS _sub ORDER BY _sub.%I ASC;',
                            v_qry.fetch_batch_size, v_clean_query, v_qry.pagination_column
                        );
                    ELSE
                        v_page_query := format(
                            E'SELECT TOP (%s) _sub.* FROM (\n%s\n) AS _sub WHERE _sub.%I > %L ORDER BY _sub.%I ASC;',
                            v_qry.fetch_batch_size, v_clean_query, v_qry.pagination_column, v_last_key_val, v_qry.pagination_column
                        );
                    END IF;
                ELSE
                    v_page_query := format(
                        E'SELECT _sub.* FROM (\n%s\n) AS _sub ORDER BY 1 OFFSET %s ROWS FETCH NEXT %s ROWS ONLY;',
                        v_clean_query, v_offset_rows, v_qry.fetch_batch_size
                    );
                END IF;

                v_debug_sql := format($sql$
CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8');
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password '*********');
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (row_estimate_method 'execute', query %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, * FROM "fdw".%I;
                $sql$,
                    v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, v_db_name, v_tds_version,
                    v_user_mapping, v_srv_md5, v_srv.auth_user,
                    v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query,
                    v_qry.target_schema, v_ingest_table, v_insert_cols,
                    v_srv.ip_text, v_srv.port, v_ftbl_md5
                );

                BEGIN
                    EXECUTE format('ALTER FOREIGN TABLE "fdw".%I OPTIONS (SET query %L);', v_ftbl_md5, v_page_query);

                    IF v_has_keyset THEN
                        EXECUTE format($sql$
                            WITH _batch AS (
                                INSERT INTO %I.%I (ip_server, port, %s)
                                SELECT %L::INET, %s::INT, * FROM "fdw".%I
                                RETURNING %I::TEXT AS _k
                            )
                            SELECT COUNT(*), MAX(_k) FROM _batch;
                        $sql$,
                            v_qry.target_schema, v_ingest_table, v_insert_cols,
                            v_srv.ip_text, v_srv.port, v_ftbl_md5,
                            v_qry.pagination_column
                        ) INTO v_rows_batch, v_next_key_val;

                        IF v_next_key_val IS NOT NULL THEN
                            v_last_key_val := v_next_key_val;
                        END IF;
                    ELSE
                        EXECUTE format($sql$
                            INSERT INTO %I.%I (ip_server, port, %s)
                            SELECT %L::INET, %s::INT, * FROM "fdw".%I;
                        $sql$,
                            v_qry.target_schema, v_ingest_table, v_insert_cols,
                            v_srv.ip_text, v_srv.port, v_ftbl_md5
                        );
                        GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                        v_offset_rows := v_offset_rows + v_rows_batch;
                    END IF;

                    v_total_rows_term := v_total_rows_term + v_rows_batch;
                    v_is_last := (v_rows_batch < v_qry.fetch_batch_size);

                    INSERT INTO fdw.log_exec_query (
                        task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                        status, rows_affected, error_msg, query_exec, start_time
                    ) VALUES (
                        p_task_id, v_batch_group_id, v_fetch_seq, v_is_last, p_id_server, p_id_query, v_db_name,
                        'OK', v_rows_batch, NULL, NULL, v_batch_start
                    );
                EXCEPTION
                    WHEN QUERY_CANCELED THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[MSSQL-PAGED] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                        VALUES (p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                        COMMIT;
                        EXIT;
                    WHEN OTHERS THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[MSSQL-PAGED] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                        VALUES (p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                        COMMIT;
                        EXIT;
                END;

                COMMIT;

                IF p_verbose THEN
                    RAISE NOTICE '[MSSQL-PAGED] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                        v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
                END IF;

                EXIT WHEN v_is_last;

                IF v_eff_delay_ms > 0 THEN
                    IF p_verbose THEN
                        RAISE NOTICE '[MSSQL-PAGED] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                    END IF;
                    PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
                END IF;
            END LOOP;
        ELSE
            v_batch_start := clock_timestamp();

            IF p_verbose THEN
                RAISE NOTICE '[MSSQL-DIRECT] Ejecutando extracción directa (Single-Shot)...';
            END IF;

            BEGIN
                EXECUTE format($sql$
                    INSERT INTO %I.%I (ip_server, port, %s)
                    SELECT %L::INET, %s::INT, * FROM "fdw".%I;
                $sql$,
                    v_qry.target_schema, v_ingest_table, v_insert_cols,
                    v_srv.ip_text, v_srv.port, v_ftbl_md5
                );
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

                INSERT INTO fdw.log_exec_query (
                    task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                    status, rows_affected, error_msg, query_exec, start_time
                ) VALUES (
                    p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name,
                    'OK', v_rows_batch, NULL, NULL, v_batch_start
                );

                IF p_verbose THEN
                    RAISE NOTICE '[MSSQL-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
                END IF;
            EXCEPTION
                WHEN QUERY_CANCELED THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[MSSQL-DIRECT] Cancelado: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[MSSQL-DIRECT] Error: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            END;

            COMMIT;
        END IF;

        IF p_verbose THEN
            RAISE NOTICE '[MSSQL-TDS] Limpiando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
        END IF;

        BEGIN EXECUTE format('DROP FOREIGN TABLE IF EXISTS "fdw".%I', v_ftbl_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN EXECUTE format('DROP USER MAPPING IF EXISTS FOR %I SERVER %I', v_user_mapping, v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        COMMIT;
        RETURN;
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_execute_remote_query(INT, INT, VARCHAR, TEXT, BOOLEAN, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_execute_remote_query(INT, INT, VARCHAR, TEXT, BOOLEAN, BIGINT) IS
'¿QUÉ HACE?: Ejecuta una consulta remota en PostgreSQL (dblink) o SQL Server (tds_fdw) y guarda el resultado en su tabla destino local.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); inserta los datos en la tabla destino, audita en fdw.log_exec_query y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Valida servidor/query/versión/BD, descifra la credencial en RAM, extrae directo o paginado por lotes con COMMIT y limpia conexiones efímeras.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_id_query (INT, obligatorio): ID de la consulta en fdw.cat_queries.
- p_db_name (VARCHAR, default NULL): Base de datos destino; NULL usa default_db del servidor.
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





 