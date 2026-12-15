/* =========================================================================================
   ██████╗ ██████╗  █████╗      ███████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ 
   ██╔══██╗██╔══██╗██╔══██╗     ██╔════╝██╔═══██╗██║   ██║██╔══██╗██║══██╗
   ██║  ██║██████╔╝███████║     ███████╗██║   ██║██║   ██║███████║██║  ██║
   ██║  ██║██╔══██╗██╔══██║     ╚════██║██║▄▄ ██║██║   ██║██╔══██║██║  ██║
   ██████╔╝██████╔╝██║  ██║     ███████║╚██████╔╝╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ╚══▀▀═╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝ 
                               VANGUARD BLACK-OPS

   LABORATORIO 01 : Extracción Paginada por Lotes (fetch_batch_size y fetch_delay_ms)
   ARCHIVO GITHUB : labs/01_lab_paginated_batch_extraction.sql
   MOTORES        : PostgreSQL (Cursor dblink_fetch) y SQL Server (Paginación Keyset / OFFSET)
=========================================================================================

   1. VISIÓN GENERAL (¿PARA QUÉ SIRVE ESTE LABORATORIO?)
   -----------------------------------------------------------------------------------------
   Cuando necesitas extraer tablas con cientos de miles o millones de filas desde un servidor
   remoto, traer toda la información de un solo golpe puede saturar la memoria RAM local,
   ahogar la red o generar bloqueos largos en el servidor origen.

   Este laboratorio demuestra cómo configurar el motor para extraer datos en pequeños lotes
   controlados ("chunks") aplicando pausas configurables entre cada lote:
   • fetch_batch_size : Define cuántas filas se traen por cada viaje (ej. 50 filas por lote).
                        Cada lote hace COMMIT real en PostgreSQL liberando memoria al instante.
   • fetch_delay_ms   : Define una pausa en milisegundos entre cada lote (ej. 100 ms) para
                        que el servidor remoto "respire" y no se sature su CPU o disco.
   • pagination_column: (Opcional en SQL Server) Permite paginación ultra-rápida tipo Keyset
                        usando una columna incremental en lugar de OFFSET/FETCH tradicional.

   2. COMPORTAMIENTO SIN DISCOVERY PREVIO (lvl_exec = 'SERVER' vs 'DATABASE')
   -----------------------------------------------------------------------------------------
   Este laboratorio está configurado con lvl_exec = 'SERVER' para que puedas ejecutarlo de
   inmediato sin necesidad de haber corrido sp_orchestrate_discovery previamente:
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
   - Configurarás dos consultas de prueba (una para PostgreSQL y otra para SQL Server)
     generando 230 filas sintéticas remotas sin necesitar tablas grandes preexistentes.
   - Verás cómo el motor divide automáticamente esas 230 filas en 5 lotes (50 + 50 + 50 + 50 + 30).
   - Auditarás cada lote individual en fdw.vw_log_exec_query y el resumen ejecutivo de la
     corrida completa en fdw.vw_log_fetch_summary.
   - Limpiarás todos los objetos y registros creados al finalizar sin dejar rastro.

   4. REQUISITOS Y VALORES QUE DEBES REEMPLAZAR ANTES DE EJECUTAR
   -----------------------------------------------------------------------------------------
   Busca la etiqueta [REEMPLAZAR] en la Sección A y ajusta únicamente estos 3 datos:
   1) Tu llave maestra de bóveda   : Reemplaza 'TU_LLAVE_MAESTRA_AQUI' por tu passphrase real.
   2) IP y Puerto de PostgreSQL    : Reemplaza '192.0.2.10' y 5432 por un servidor PG activo
                                     registrado en tu tabla fdw.cat_servers (o comenta ese bloque
                                     si solo tienes SQL Server).
   3) IP y Puerto de SQL Server    : Reemplaza '192.0.2.20' y 1433 por un servidor MSSQL activo
                                     registrado en tu tabla fdw.cat_servers (o comenta ese bloque
                                     si solo tienes PostgreSQL).
========================================================================================= */


-- =========================================================================================
-- SECCIÓN A: CONFIGURACIÓN DEL LABORATORIO (METADATOS, REGLAS Y TABLAS FÍSICAS)
-- =========================================================================================

-- [REEMPLAZAR] Carga tu llave maestra de bóveda en la sesión actual para cifrado/descifrado
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_AQUI';

BEGIN;

-- -----------------------------------------------------------------------------------------
-- PASO 1: Registrar las tablas destino en el catálogo maestro (fdw.cat_target_tables)
-- Usaremos esquemas 'psql' y 'mssql' con particionamiento automático (prttb) y snapshot vigente.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_tables (
    target_schema, target_table, is_partitioned, keep_latest_snapshot, description
) VALUES
    ('psql',  'lab_batch_items', TRUE, TRUE, 'Laboratorio 01: Prueba de extracción paginada por cursor en PostgreSQL'),
    ('mssql', 'lab_batch_items', TRUE, TRUE, 'Laboratorio 01: Prueba de extracción paginada Keyset en SQL Server')
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 2: Definir las columnas exactas que devolverán las consultas (fdw.cat_target_columns)
-- El orden (column_order) y el tipo de dato deben coincidir con el SELECT remoto.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'item_id',     'INT'),
    (2, 'item_code',   'VARCHAR(50)'),
    (3, 'batch_label', 'VARCHAR(100)'),
    (4, 'created_at',  'TIMESTAMPTZ')
) AS v(ord, col, dtype)
WHERE (t.target_schema = 'psql'  AND t.target_table = 'lab_batch_items')
   OR (t.target_schema = 'mssql' AND t.target_table = 'lab_batch_items')
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- -----------------------------------------------------------------------------------------
-- PASO 3A: Registrar la consulta paginada para POSTGRESQL (Usa cursor dblink_fetch)
-- • lvl_exec         = 'SERVER' -> Corre directo contra default_db sin requerir Discovery.
-- • fetch_batch_size = 50       -> Extraerá de 50 en 50 filas haciendo COMMIT por lote.
-- • fetch_delay_ms   = 100      -> Esperará 100 milisegundos entre cada lote.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, pagination_column,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'lab_batch_items'),
    'lab_pg_paginated_extract',
    $pgsql$
    SELECT
        gs AS item_id,
        ('PG-ITEM-' || lpad(gs::TEXT, 4, '0'))::VARCHAR(50) AS item_code,
        ('Lote simulado PostgreSQL #' || ((gs - 1) / 50 + 1))::VARCHAR(100) AS batch_label,
        clock_timestamp() AS created_at
    FROM generate_series(1, 230) AS gs
    $pgsql$,
    'SERVER',   -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    50,         -- Tamaño de cada lote (50 filas)
    100,        -- Pausa anti-saturación entre lotes (100 ms)
    NULL,       -- PostgreSQL usa cursor nativo dblink_fetch, no requiere pagination_column
    '10.0',
    '999',
    'Laboratorio 01: Extracción por lotes mediante cursor dblink_fetch en PostgreSQL'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query            = EXCLUDED.query,
    id_target_table  = EXCLUDED.id_target_table,
    fetch_batch_size = EXCLUDED.fetch_batch_size,
    fetch_delay_ms   = EXCLUDED.fetch_delay_ms,
    is_active        = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 3B: Registrar la consulta paginada para SQL SERVER (Usa paginación Keyset)
-- • lvl_exec          = 'SERVER'  -> Corre directo contra default_db/master sin Discovery.
-- • fetch_batch_size  = 50        -> Extraerá de 50 en 50 filas.
-- • fetch_delay_ms    = 100       -> Esperará 100 milisegundos entre cada lote.
-- • pagination_column = 'item_id' -> Columna numérica única para avanzar rápido sin OFFSET.
-- -----------------------------------------------------------------------------------------
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, pagination_column,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'lab_batch_items'),
    'lab_mssql_paginated_extract',
    $tsql$
    WITH n AS (
        SELECT TOP (230) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS item_id
        FROM sys.all_objects a CROSS JOIN sys.all_objects b
    )
    SELECT
        CAST(item_id AS INT) AS item_id,
        CAST('MS-ITEM-' + RIGHT('0000' + CAST(item_id AS VARCHAR(4)), 4) AS VARCHAR(50)) AS item_code,
        CAST('Lote simulado SQL Server #' + CAST(((item_id - 1) / 50 + 1) AS VARCHAR(10)) AS VARCHAR(100)) AS batch_label,
        SYSDATETIMEOFFSET() AS created_at
    FROM n
    $tsql$,
    'SERVER',    -- Ejecución a nivel de instancia (no depende de cat_databases ni cat_db_health)
    50,          -- Tamaño de cada lote (50 filas)
    100,         -- Pausa anti-saturación entre lotes (100 ms)
    'item_id',   -- Activa paginación Keyset ultra-rápida sobre la columna item_id
    '11.0',
    '999',
    'Laboratorio 01: Extracción por lotes mediante paginación Keyset en SQL Server'
)
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query             = EXCLUDED.query,
    id_target_table   = EXCLUDED.id_target_table,
    fetch_batch_size  = EXCLUDED.fetch_batch_size,
    fetch_delay_ms    = EXCLUDED.fetch_delay_ms,
    pagination_column = EXCLUDED.pagination_column,
    is_active         = TRUE;

-- -----------------------------------------------------------------------------------------
-- PASO 4: Asignar reglas de agenda (fdw.cat_query_schedules)
-- Usamos el ciclo 'ON_DEMAND' para no interferir con tus ejecuciones diarias automáticas.
-- -----------------------------------------------------------------------------------------

-- 4A. [REEMPLAZAR] Cambia '192.0.2.10' y 5432 por la IP y puerto de tu servidor PostgreSQL
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 01 PostgreSQL'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.10'::INET   -- <--- [REEMPLAZAR] IP de tu servidor PostgreSQL
 AND srv.port      = 5432                 -- <--- [REEMPLAZAR] Puerto de tu servidor PostgreSQL
WHERE q.query_name     = 'lab_pg_paginated_extract'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- 4B. [REEMPLAZAR] Cambia '192.0.2.20' y 1433 por la IP y puerto de tu servidor SQL Server
INSERT INTO fdw.cat_query_schedules (
    id_query, id_schedule, rule_type, id_server, priority, description
)
SELECT q.id_query, sc.id_schedule, 'INCLUDE', srv.id_server, 10, 'Regla Lab 01 SQL Server'
FROM fdw.cat_queries q
CROSS JOIN fdw.cat_schedules sc
JOIN fdw.cat_servers srv
  ON srv.ip_server = '192.0.2.20'::INET   -- <--- [REEMPLAZAR] IP de tu servidor SQL Server
 AND srv.port      = 1433                 -- <--- [REEMPLAZAR] Puerto de tu servidor SQL Server
WHERE q.query_name     = 'lab_mssql_paginated_extract'
  AND sc.schedule_code = 'ON_DEMAND'
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------------------
-- PASO 5: Crear físicamente las tablas históricas (his_*) y vigentes en PostgreSQL
-- -----------------------------------------------------------------------------------------
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'psql',  p_target_table => 'lab_batch_items', p_verbose => TRUE);
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'mssql', p_target_table => 'lab_batch_items', p_verbose => TRUE);

COMMIT;


-- =========================================================================================
-- SECCIÓN B: EJECUCIÓN DEL LABORATORIO Y VALIDACIÓN DE RESULTADOS
-- =========================================================================================

-- 1. Verificar que el motor de agenda detecta las consultas configuradas bajo 'ON_DEMAND'
--    Al ser consultas de nivel SERVER y usar p_require_healthy => FALSE, verás que se resuelven
--    de inmediato tomando default_db y server_version de cat_servers sin requerir Discovery.
SELECT id_server, ip_server, port, dbms_name, query_name, target_db_name,
       fetch_batch_size, fetch_delay_ms
FROM fdw.fn_get_scheduled_queries(
    p_run_date        => CURRENT_DATE,
    p_schedule_code   => 'ON_DEMAND',
    p_require_healthy => FALSE
)
WHERE query_name IN ('lab_pg_paginated_extract', 'lab_mssql_paginated_extract');

-- 2. Ejecutar el orquestador multi-hilo para el ciclo 'ON_DEMAND'
--    Nota: Si las consultas fueran de nivel DATABASE en lugar de SERVER, sí necesitarías
--    haber ejecutado sp_orchestrate_discovery al menos una vez para poblar fdw.cat_databases.
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
    p_schedule_code         => 'ON_DEMAND',
    p_max_workers           => 4,
    p_require_healthy       => FALSE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);

-- 3. VALIDACIÓN A: Resumen ejecutivo de lotes por corrida (fdw.vw_log_fetch_summary)
--    Aquí comprobarás que total_fetches = 5 (lotes 1 al 5) y total_rows_fetched = 230.
SELECT batch_group_id, ip_server, port, query_name, total_fetches, total_rows_fetched,
       final_status, first_fetch_start_time, last_fetch_end_time, total_duration_sec
FROM fdw.vw_log_fetch_summary
WHERE query_name IN ('lab_pg_paginated_extract', 'lab_mssql_paginated_extract')
ORDER BY first_fetch_start_time DESC;

-- 4. VALIDACIÓN B: Detalle individual lote por lote (fdw.vw_log_exec_query)
--    Verás exactamente 4 lotes de 50 filas (is_last_fetch = false) y 1 lote final de 30 filas
--    (is_last_fetch = true) por cada motor ejecutado.
SELECT id, batch_group_id, fetch_seq, is_last_fetch, ip_server, query_name,
       status, rows_affected, duration_sec
FROM fdw.vw_log_exec_query
WHERE query_name IN ('lab_pg_paginated_extract', 'lab_mssql_paginated_extract')
ORDER BY query_name, batch_group_id DESC, fetch_seq ASC;

-- 5. VALIDACIÓN C: Inspeccionar los datos reales almacenados en las tablas vigentes
SELECT 'POSTGRESQL' AS motor, COUNT(*) AS total_filas, MIN(item_id) AS min_id, MAX(item_id) AS max_id
FROM psql.lab_batch_items
UNION ALL
SELECT 'SQLSERVER'  AS motor, COUNT(*) AS total_filas, MIN(item_id) AS min_id, MAX(item_id) AS max_id
FROM mssql.lab_batch_items;

SELECT * FROM psql.lab_batch_items  ORDER BY item_id LIMIT 10;
SELECT * FROM mssql.lab_batch_items ORDER BY item_id LIMIT 10;


-- =========================================================================================
-- SECCIÓN C: DESMONTAJE Y LIMPIEZA TOTAL DEL LABORATORIO (TEARDOWN)
-- Ejecuta este bloque cuando termines tus pruebas para dejar el entorno 100% limpio.
-- =========================================================================================
BEGIN;

-- 1. Eliminar reglas de agenda del laboratorio
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_paginated_extract', 'lab_mssql_paginated_extract')
);

-- 2. Eliminar registros de auditoría de ejecución del laboratorio
DELETE FROM fdw.log_exec_query
WHERE id_query IN (
    SELECT id_query FROM fdw.cat_queries
    WHERE query_name IN ('lab_pg_paginated_extract', 'lab_mssql_paginated_extract')
);

-- 3. Eliminar las consultas del catálogo
DELETE FROM fdw.cat_queries
WHERE query_name IN ('lab_pg_paginated_extract', 'lab_mssql_paginated_extract');

-- 4. Eliminar las definiciones de columnas y tablas destino del catálogo
DELETE FROM fdw.cat_target_columns
WHERE id_target_table IN (
    SELECT id_target_table FROM fdw.cat_target_tables
    WHERE (target_schema = 'psql'  AND target_table = 'lab_batch_items')
       OR (target_schema = 'mssql' AND target_table = 'lab_batch_items')
);

DELETE FROM fdw.cat_target_tables
WHERE (target_schema = 'psql'  AND target_table = 'lab_batch_items')
   OR (target_schema = 'mssql' AND target_table = 'lab_batch_items');

-- 5. Eliminar las políticas de particionamiento en prttb y las tablas físicas creadas
DELETE FROM prttb.ctl_partition_policy
WHERE (target_schema = 'psql'  AND target_table = 'his_lab_batch_items')
   OR (target_schema = 'mssql' AND target_table = 'his_lab_batch_items');

DROP TABLE IF EXISTS psql.his_lab_batch_items CASCADE;
DROP TABLE IF EXISTS psql.lab_batch_items CASCADE;
DROP TABLE IF EXISTS mssql.his_lab_batch_items CASCADE;
DROP TABLE IF EXISTS mssql.lab_batch_items CASCADE;

COMMIT;
