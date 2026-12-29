-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.instance_properties (3 RANGOS DE VERSIÓN: PG 8.0 -> 18.99)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_instance_properties + Vigente psql.instance_properties)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'instance_properties',
    TRUE,
    TRUE,
    'PG: Propiedades de instancia, directorios de configuración, uptime y estado de servicio (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 12 Columnas de Negocio en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'instance_properties'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'dbms',                      'VARCHAR(255)'),
    (2,  'version',                   'VARCHAR(255)'),
    (3,  'architecture_sql',          'VARCHAR(255)'),
    (4,  'data_directory',            'VARCHAR(255)'),
    (5,  'postgresql_conf_directory', 'VARCHAR(255)'),
    (6,  'hba_file_directory',        'VARCHAR(255)'),
    (7,  'ident_file_directory',      'VARCHAR(255)'),
    (8,  'log_directory',             'VARCHAR(255)'),
    (9,  'binary_directory',          'TEXT'),
    (10, 'status_systemctl',          'TEXT'),
    (11, 'uptime_psql',               'TIMESTAMP'),
    (12, 'last_time_reload',          'TIMESTAMP')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'instance_properties';

-- 3. Aprovisionar Físicamente psql.his_instance_properties (particionada prttb.psql_his_instance_properties_*) + psql.instance_properties (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'instance_properties',
    p_verbose       => TRUE
);

-- 4. Registrar las 3 Versiones de la Consulta instance_properties (INTACTAS) usando Dollar-Quoting Etiquetado
INSERT INTO fdw.cat_queries (
    id_dbms,
    id_target_table,
    query_name,
    query,
    lvl_exec,
    fetch_batch_size,
    fetch_delay_ms,
    process_timeout_sec,
    min_version,
    max_version,
    description
)
VALUES
    -- Rango 1: PostgreSQL 8.00 - 8.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'instance_properties'),
        'instance_properties',
$q_inst_v8$
select
'PSQL'  as DBMS
,setting as version
,substring(version() FROM 'x86_64|i386|i686') AS architecture_sql
,(select setting from pg_settings where name = 'data_directory') as data_directory
,(select setting from pg_settings where name = 'config_file')   as  postgresql_conf_directory
,(select setting from pg_settings where name = 'hba_file') as hba_file_directory
,(select setting from pg_settings where name = 'ident_file')   as  ident_file_directory
,(select setting from pg_settings where name = 'log_directory') as log_directory
,null as binary_directory
,null as status_systemctl
,pg_postmaster_start_time()::timestamp AS uptime_psql
,null as last_time_reload
from pg_settings where   name = 'server_version' ;
$q_inst_v8$,
        'SERVER',
        0,
        0,
        NULL,
        8.00,
        8.99,
        'PG 8.x: Propiedades de instancia y directorios de configuración (fun_daily_task)'
    ),

    -- Rango 2: PostgreSQL 9.00 - 10.99
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'instance_properties'),
        'instance_properties',
$q_inst_v9$
select
        'PSQL'  as DBMS
        ,setting as version
        ,substring(version() FROM 'x86_64|i386|i686') AS architecture_sql
        ,(select setting from pg_settings where name = 'data_directory') as data_directory
        ,(select setting from pg_settings where name = 'config_file')   as  postgresql_conf_directory
        ,(select setting from pg_settings where name = 'hba_file') as hba_file_directory
        ,(select setting from pg_settings where name = 'ident_file')   as  ident_file_directory
        ,(select setting from pg_settings where name = 'log_directory') as log_directory
        ,null as binary_directory
        ,null as status_systemctl
        ,pg_postmaster_start_time()::timestamp AS uptime_psql
        ,pg_conf_load_time()::timestamp as last_time_reload
from pg_settings where   name = 'server_version' ;
$q_inst_v9$,
        'SERVER',
        0,
        0,
        NULL,
        9.00,
        10.99,
        'PG 9.0-10.x: Propiedades de instancia con pg_conf_load_time (fun_daily_task)'
    ),

    -- Rango 3: PostgreSQL 11.00 - 18.99 (consulta original intacta delimitada con $q_inst_v11$)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'instance_properties'),
        'instance_properties',
$q_inst_v11$
        -- 1. Limpieza y creación de la tabla temporal remota
        DROP TABLE IF EXISTS tmp_bin_systemctl2;

        CREATE TEMP TABLE tmp_bin_systemctl2 (
            binary_directory text,
            status_systemctl text
        );

        -- 2. Extracción de procesos (|| true evita el error de exit status 1 si grep no halla resultados)
        COPY tmp_bin_systemctl2(binary_directory)
        FROM PROGRAM $$ ps -fea 2>/dev/null | grep /pgsql | grep -Ev "color=auto|grep /pgsql" | sed 's|^[^/]*||' || true $$;

        -- 3. Extracción de estado de servicios systemctl (|| true neutraliza exit status 1)
        COPY tmp_bin_systemctl2(status_systemctl)
        FROM PROGRAM $$ systemctl list-unit-files postgresql*.service 2>/dev/null | grep -Eiv "UNIT" || true $$;

        -- 4. Consulta consolidada de parámetros y agregados
        SELECT
            'PSQL'::varchar(255) AS DBMS,
            setting::varchar(255) AS version,
            substring(version() FROM 'x86_64|i386|i686')::varchar(255) AS architecture_sql,
            (SELECT setting FROM pg_settings WHERE name = 'data_directory')::varchar(255) AS data_directory,
            (SELECT setting FROM pg_settings WHERE name = 'config_file')::varchar(255) AS postgresql_conf_directory,
            (SELECT setting FROM pg_settings WHERE name = 'hba_file')::varchar(255) AS hba_file_directory,
            (SELECT setting FROM pg_settings WHERE name = 'ident_file')::varchar(255) AS ident_file_directory,
            (SELECT setting FROM pg_settings WHERE name = 'log_directory')::varchar(255) AS log_directory,
            (SELECT COALESCE(array_to_string(array_agg(binary_directory), chr(10)), 'N/A') FROM tmp_bin_systemctl2 WHERE binary_directory IS NOT NULL) AS binary_directory,
            (SELECT COALESCE(array_to_string(array_agg(status_systemctl), chr(10)), 'N/A') FROM tmp_bin_systemctl2 WHERE status_systemctl IS NOT NULL) AS status_systemctl,
            pg_postmaster_start_time()::timestamp AS uptime_psql,
            pg_conf_load_time()::timestamp AS last_time_reload
        FROM pg_settings
        WHERE name = 'server_version';
$q_inst_v11$,
        'SERVER',
        0,
        0,
        NULL,
        11.00,
        18.99,
        'PG 11-18.x: Propiedades de instancia, procesos binarios y servicio systemd (fun_daily_task)'
    )
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET id_target_table     = EXCLUDED.id_target_table,
    query               = EXCLUDED.query,
    lvl_exec            = EXCLUDED.lvl_exec,
    fetch_batch_size    = EXCLUDED.fetch_batch_size,
    fetch_delay_ms      = EXCLUDED.fetch_delay_ms,
    process_timeout_sec = EXCLUDED.process_timeout_sec,
    description         = EXCLUDED.description,
    is_active           = TRUE;

-- 5. Registrar Agenda Diaria (fun_daily_task -> DAILY) para las 3 variantes de versión
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'instance_properties'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_daily_task: Inventario diario de propiedades de instancia PG (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL'
  AND q.query_name = 'instance_properties';

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE q.query_name = 'instance_properties'
ORDER BY q.min_version;