/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 07 : Recolección Multi-Base de Datos (lvl_exec = 'DATABASE') por Ambiente
   ARCHIVO GITHUB : labs/07_lab_database_level_environment_filter.sql
   MOTOR          : SQL Server (Escalable a decenas/cientos de bases de datos de usuario)
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   Cuando administras docenas de servidores con cientos de bases de datos, no quieres
   registrar una regla manual por cada base de datos ni tampoco ejecutar auditorías de
   negocio sobre entornos de desarrollo ('DEV', 'QA') o sobre bases de datos internas del
   motor ('master', 'model', 'msdb', 'tempdb').

   Este laboratorio demuestra cómo automatizar la recolección multi-base de datos con 3
   capacidades clave del framework:
   • lvl_exec = 'DATABASE':
       El orquestador toma una sola plantilla SQL y la dispara en paralelo contra TODAS las
       bases de datos activas descubiertas dentro de cada servidor que cumpla las reglas.
   • Segmentación por Ambiente (environment = 'PROD'):
       En lugar de listar servidor por servidor, la regla INCLUDE apunta por ambiente
       ('PROD'), cubriendo automáticamente cualquier servidor productivo nuevo que des de alta
       en el futuro.
   • Regla de Lista Blanca (Default-Deny) + Exclusión de Bases de Sistema:
       El motor siempre requiere una regla 'INCLUDE' base antes de aplicar reglas 'EXCLUDE'
       (si solo agregas 'EXCLUDE' sin 'INCLUDE', devolverá 0 tareas). Aquí incluimos todas
       las BDs de 'PROD' y excluimos de un golpe las bases internas del sistema y pruebas.

   2. REQUISITO INDISPENSABLE PARA lvl_exec = 'DATABASE' (INVENTARIO EN cat_databases)
   -----------------------------------------------------------------------------------------
   A diferencia de las consultas de nivel 'SERVER' (que corren directo contra default_db sin
   necesitar Discovery), las consultas de nivel 'DATABASE' SIEMPRE leen el inventario de
   bases de datos registradas en fdw.cat_databases con status = 1:
   • Si nunca has corrido fdw.sp_orchestrate_discovery para ese servidor, fn_get_scheduled_queries
     devolverá 0 tareas aunque pases p_require_healthy => FALSE.
   • Por eso, en la Sección B ejecutaremos primero un Discovery rápido sobre tu servidor
     antes de lanzar la recolección multi-base de datos.

   3. ¿QUÉ VAS A LOGRAR AL COMPLETARLO?
   -----------------------------------------------------------------------------------------
   - Registrarás una consulta de nivel 'DATABASE' que extrae el inventario de tablas de
     usuario, conteo de filas y espacio ocupado (MB) dentro de cada base de datos.
   - Configurarás una regla INCLUDE por ambiente ('PROD') y reglas EXCLUDE para omitir
     'master', 'model', 'msdb', 'tempdb' y cualquier base que contenga '%prueba%'.
   - Ejecutarás el Discovery rápido + el Orquestador Multi-Hilo para recolectar todas las
     bases de datos productivas de negocio en paralelo y consolidar su fotografía vigente.
   - Limpiarás todos los objetos y registros creados al finalizar.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en las Secciones A y B y ajusta únicamente estos 2 datos:
   1) Tu llave maestra de bóveda : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de SQL Server  : Reemplaza '192.0.2.20' y 1433 por un servidor SQL Server
                                   real registrado en fdw.cat_servers (asegúrate de que tenga
                                   environment = 'PROD' o cambia 'PROD' por su ambiente).
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (METADATOS, REGLAS POR AMBIENTE Y TABLA)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar tabla destino dual (Particionada en prttb + Fotografía Vigente)
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES (
    'mssql',
    'lab_prod_db_table_sizes',
    TRUE,
    TRUE,
    'Laboratorio 07: Inventario de tablas y tamaño en MB por cada base de datos en PROD'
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
    (1, 'db_name',      'VARCHAR(128)'),
    (2, 'schema_name',  'VARCHAR(128)'),
    (3, 'table_name',   'VARCHAR(128)'),
    (4, 'row_count',    'BIGINT'),
    (5, 'total_mb',     'NUMERIC(12,2)'),
    (6, 'captured_at',  'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql'
  AND t.target_table  = 'lab_prod_db_table_sizes'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3: Registrar la consulta recolectora a nivel DATABASE (fdw.cat_queries)
-- Observa que lvl_exec = 'DATABASE': DB_NAME() devolverá dinámicamente el nombre de cada
-- base de datos sobre la que el worker abra sesión en paralelo.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'lab_prod_db_table_sizes'),
    'lab_mssql_prod_table_sizes',
    $tsql$
    SELECT
        CAST(DB_NAME() AS VARCHAR(128)) AS db_name,
        CAST(s.name AS VARCHAR(128))    AS schema_name,
        CAST(t.name AS VARCHAR(128))    AS table_name,
        CAST(SUM(CASE WHEN p.index_id IN (0, 1) THEN p.rows ELSE 0 END) AS BIGINT) AS row_count,
        CAST(ROUND((SUM(a.total_pages) * 8.0) / 1024.0, 2) AS NUMERIC(12,2))     AS total_mb,
        SYSDATETIMEOFFSET()             AS captured_at
    FROM sys.tables t
    INNER JOIN sys.schemas s          ON t.schema_id = s.schema_id
    INNER JOIN sys.partitions p       ON t.object_id = p.object_id
    INNER JOIN sys.allocation_units a ON p.partition_id = a.container_id
    WHERE t.is_ms_shipped = 0
    GROUP BY s.name, t.name
    $tsql$,
    'DATABASE', -- [CLAVE] Ejecuta la consulta dentro de cada BD aprobada del servidor
    0,
    '11.0',
    '999',
    'Laboratorio 07: Extrae filas y MB por tabla en cada base de datos de negocio'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    lvl_exec        = EXCLUDED.lvl_exec,
    is_active       = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Configurar Reglas de Agenda por AMBIENTE ('PROD') + Exclusiones de Sistema
-- Recuerda: Primero habilitamos el universo con INCLUDE (Default-Deny) y luego restamos
-- con EXCLUDE las bases de datos de sistema y de pruebas.
-- -----------------------------------------------------------------------------------------

-- 4A. Regla INCLUDE por Ambiente: Aplica a TODOS los servidores con environment = 'PROD'
--     (id_server = NULL, environment = 'PROD', db_name = NULL, db_pattern = NULL)
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, environment, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', 'PROD', NULL, NULL, NULL, 100,
       'Incluir todas las bases de datos de los servidores en ambiente PROD'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
WHERE q.query_name     = 'lab_mssql_prod_table_sizes'
  AND sc.schedule_code = 'ON_DEMAND'
  AND NOT EXISTS (
      SELECT 1 FROM fdw.cat_query_schedules qs
      WHERE qs.id_query = q.id_query AND qs.id_schedule = sc.id_schedule
        AND qs.rule_type = 'INCLUDE' AND qs.environment = 'PROD'
  );

-- 4B. Reglas EXCLUDE: Bloquear bases de datos internas de SQL Server y bases de prueba
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, environment, id_server, db_name, db_pattern, priority, description
)
SELECT q.id_query, sc.id_schedule, 'EXCLUDE', 'PROD', NULL, ex.db_exact, ex.db_pat, 50,
       ex.motivo
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
CROSS JOIN (VALUES
    ('master',   NULL,       'Excluir BD de sistema master'),
    ('model',    NULL,       'Excluir BD de sistema model'),
    ('msdb',     NULL,       'Excluir BD de sistema msdb'),
    ('tempdb',   NULL,       'Excluir BD de sistema tempdb'),
    (NULL,       '%prueba%', 'Excluir cualquier BD que contenga la palabra prueba')
) AS ex(db_exact, db_pat, motivo)
WHERE q.query_name     = 'lab_mssql_prod_table_sizes'
  AND sc.schedule_code = 'ON_DEMAND'
  AND NOT EXISTS (
      SELECT 1 FROM fdw.cat_query_schedules qs
      WHERE qs.id_query = q.id_query AND qs.id_schedule = sc.id_schedule
        AND qs.rule_type = 'EXCLUDE' AND qs.environment = 'PROD'
        AND COALESCE(qs.db_name, '')    = COALESCE(ex.db_exact, '')
        AND COALESCE(qs.db_pattern, '') = COALESCE(ex.db_pat, '')
  );

-- -----------------------------------------------------------------------------------------
-- PASO 5: Aprovisionar las tablas físicas (mssql.his_lab_prod_db_table_sizes + vigente)
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'lab_prod_db_table_sizes',
    p_verbose       => TRUE
);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: DISCOVERY PREVIO, EJECUCIÓN MULTI-BD Y VALIDACIÓN DE DATOS
-- =========================================================================================

-- 1. Ejecutar Discovery rápido sobre tu servidor SQL Server para poblar fdw.cat_databases
--    (Indispensable para consultas con lvl_exec = 'DATABASE').
--    [REEMPLAZAR] Cambia '192.0.2.20' y 1433 por la IP y puerto de tu servidor SQL Server.
CALL fdw.sp_orchestrate_discovery(
    p_server_ids => ARRAY(
        SELECT id_server FROM fdw.cat_servers
        WHERE ip_server = '192.0.2.20'::INET AND port = 1433 -- <--- [REEMPLAZAR]
    ),
    p_max_workers  => 4,
    p_run_db_probe => FALSE, -- Discovery rápido sin sondeo individual de BDs
    p_verbose      => TRUE
);

-- 2. Verificar qué bases de datos aprobó el resolutor de agenda para 'PROD'
--    Comprobarás que master, model, msdb, tempdb y *prueba* fueron excluidas, dejando
--    únicamente las bases de datos de negocio activas en servidores con environment = 'PROD'.
SELECT id_server, ip_server, port, query_name, target_db_name, schedule_code, priority
FROM fdw.fn_get_scheduled_queries(
    p_run_date        => CURRENT_DATE,
    p_schedule_code   => 'ON_DEMAND',
    p_require_healthy => TRUE
)
WHERE query_name = 'lab_mssql_prod_table_sizes'
ORDER BY ip_server, target_db_name;

-- 3. Ejecutar el orquestador multi-hilo para recolectar todas las BDs aprobadas en paralelo
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => TRUE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- 4. VALIDACIÓN A: Resumen de espacio y tablas por cada base de datos recolectada
SELECT ip_server, port, db_name,
       COUNT(*) AS total_tablas,
       SUM(row_count) AS total_filas,
       SUM(total_mb) AS espacio_total_mb
FROM mssql.lab_prod_db_table_sizes
GROUP BY ip_server, port, db_name
ORDER BY espacio_total_mb DESC;

-- 5. VALIDACIÓN B: Top 20 tablas más pesadas entre todas las bases de datos de PROD
SELECT ip_server, db_name, schema_name, table_name, row_count, total_mb, captured_at
FROM mssql.lab_prod_db_table_sizes
ORDER BY total_mb DESC
LIMIT 20;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_mssql_prod_table_sizes'
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries WHERE query_name = 'lab_mssql_prod_table_sizes'
);

-- 3. Eliminar consulta y definiciones de tabla destino del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name = 'lab_mssql_prod_table_sizes';

DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE target_schema = 'mssql' AND target_table = 'lab_prod_db_table_sizes'
);

DELETE FROM fdw.cat_target_tables
WHERE target_schema = 'mssql' AND target_table = 'lab_prod_db_table_sizes';

-- 4. Eliminar política de particionamiento en prttb y tablas físicas creadas
DELETE FROM prttb.ctl_partition_policy
WHERE target_schema = 'mssql' AND target_table = 'his_lab_prod_db_table_sizes';

DROP TABLE IF EXISTS mssql.his_lab_prod_db_table_sizes CASCADE;
DROP TABLE IF EXISTS mssql.lab_prod_db_table_sizes CASCADE;

COMMIT;
