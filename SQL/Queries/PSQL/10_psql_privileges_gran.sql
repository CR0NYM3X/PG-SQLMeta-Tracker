-- =========================================================================================
-- MIGRACIÓN HOMOLOGADA: psql.privileges_gran (10 CONSULTAS / 6 FAMILIAS DE PRIVILEGIOS)
-- =========================================================================================

-- 1. Registrar Tabla Destino en fdw.cat_target_tables (Histórica psql.his_privileges_gran + Vigente psql.privileges_gran)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'privileges_gran',
    TRUE,
    TRUE,
    'PG: Auditoría semanal de privilegios otorgados (ACL) sobre BDs, esquemas, tablas, vistas, secuencias, tipos y rutinas (DATABASE-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

-- 2. Registrar las 8 Columnas de Negocio Homologadas en fdw.cat_target_columns
DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'db_name',        'VARCHAR(255)'),
    (2, 'grantor',        'VARCHAR(255)'),
    (3, 'grantee',        'VARCHAR(255)'),
    (4, 'type',           'VARCHAR(255)'),
    (5, 'schema_name',    'VARCHAR(255)'),
    (6, 'object_name',    'VARCHAR(255)'),
    (7, 'privilege_type', 'VARCHAR(255)'),
    (8, 'is_grantable',   'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'privileges_gran';

-- 3. Aprovisionar Físicamente psql.his_privileges_gran (particionada prttb.psql_his_privileges_gran_*) + psql.privileges_gran (vigente LOGGED)
SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'privileges_gran',
    p_verbose       => TRUE
);

-- 4. Registrar las 10 Consultas de Privilegios (INTACTAS) usando Dollar-Quoting Etiquetado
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
    -- [1/10] privileges_gran_dbs (PG 8.00 - 9.29)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_dbs',
$q_priv_dbs_v8$
select
         current_database() as db_name, schema,object_name,object_type,grantor,grantee,privilege_type
        ,case
                WHEN  letter_privilege like  '%r*%' and privilege_type = 'SELECT'   then true
                WHEN  letter_privilege like  '%a*%' and privilege_type = 'INSERT'   then true
                WHEN  letter_privilege like  '%w*%' and privilege_type = 'UPDATE'   then true
                WHEN  letter_privilege like  '%d*%' and privilege_type = 'DELETE'  then true
                WHEN  letter_privilege like  '%D*%' and privilege_type = 'TRUNCATE'   then true
                WHEN  letter_privilege like  '%x*%' and privilege_type = 'REFERENCES'  then true
                WHEN  letter_privilege like  '%t*%' and privilege_type = 'TRIGGER'  then true
                WHEN  letter_privilege like  '%C*%' and privilege_type = 'CREATE'   then true
                WHEN  letter_privilege like  '%c*%' and privilege_type = 'CONNECT'   then true
                WHEN  letter_privilege like  '%T*%' and privilege_type = 'TEMPORARY'   then true
                WHEN  letter_privilege like  '%X*%' and privilege_type = 'EXECUTE'   then true
                WHEN  letter_privilege like  '%U*%' and privilege_type = 'USAGE'   then true
                WHEN  letter_privilege like  '%s*%' and privilege_type = 'SET'   then true
                WHEN  letter_privilege like  '%A*%' and privilege_type = 'ALTER SYSTEM'   then true
        else
                false
        end as is_grantable
from
(
        select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,grantee
                        ,letter_privilege
                        ,split_part(privilege_type, ',', generate_series(1, length(privilege_type) - length(replace(privilege_type, ',', '')) + 1))     as privilege_type
        from
        (
                select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,case  when grantee = '' THEN 'PUBLIC' else grantee END as grantee
                        ,letter_privilege
                        ,TRIM(
                                        BOTH ',' FROM
                                        (
                                                CASE  WHEN letter_privilege like '%r%' THEN 'SELECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%a%' THEN 'INSERT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%w%' THEN 'UPDATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%d%' THEN 'DELETE,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%D%' THEN 'TRUNCATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%x%' THEN 'REFERENCES,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%t%' THEN 'TRIGGER,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%C%' THEN 'CREATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%c%' THEN 'CONNECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%T%' THEN 'TEMPORARY,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%X%' THEN 'EXECUTE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%U%' THEN 'USAGE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%s%' THEN 'SET,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%A%' THEN 'ALTER SYSTEM,' ELSE '' END
                                        )
                                ) as privilege_type
                from(
                                SELECT
                                schema
                                ,object_name
                                ,object_type
                                ,split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length( replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 2) AS grantor
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 1) as grantee
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 2) as letter_privilege
                                FROM
                                (
                                /* AQUI VAN LOS ACL DE LOS OBJETOS  */
                                 --- BASE DE DATOS
                                 select null as schema,datname as object_name,'DATABASE' AS object_type , datacl   AS relacl   from pg_database where datacl is not null
                                )  as v
                        ) as a
        ) as a
) as a
where  not grantee in('postgres','PUBLIC')
                and pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_dbs_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        9.29,
        'PG 8.0-9.2: Privilegios otorgados a nivel de base de datos (fun_weekly_task)'
    ),

    -- [2/10] privileges_gran_dbs (PG 9.30 - 18.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_dbs',
$q_priv_dbs_v93$
---- PERMISOS DE  BASE DE DATOS   ----

select
current_database() as db_name
,r.rolname AS grantor
,e.rolname AS grantee
,'DATABASE' as type
,NULL
,datname AS object_name
,privilege_type
,is_grantable
from pg_database
JOIN LATERAL (SELECT *
FROM aclexplode(datacl) AS x) a
 ON true
 JOIN pg_authid e
  ON a.grantee = e.oid
JOIN pg_authid r
  ON a.grantor = r.oid
where  e.rolname != 'postgres' AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_dbs_v93$,
        'DATABASE',
        0,
        0,
        NULL,
        9.30,
        18.99,
        'PG 9.3-18.x: Privilegios otorgados a nivel de base de datos via aclexplode (fun_weekly_task)'
    ),

    -- [3/10] privileges_gran_fun_proc (PG 8.00 - 18.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_fun_proc',
$q_priv_funproc$
SELECT
current_database() as db_name
 ,grantor
 ,grantee
 ,b.routine_type as type
,a.routine_schema  as schema
 ,a.routine_name as object_name
 ,privilege_type
 ,case when is_grantable = 'NO'::varchar then false else true end as is_grantable
FROM information_schema.routine_privileges as a
left join information_schema.routines  as b on a.routine_name=b.routine_name
where not a.grantee in('PUBLIC','postgres')
AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_funproc$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        18.99,
        'PG 8.0-18.x: Privilegios otorgados sobre funciones y procedimientos (fun_weekly_task)'
    ),

    -- [4/10] privileges_gran_fun_sequences (PG 8.00 - 9.29)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_fun_sequences',
$q_priv_seq_v8$
select
         current_database() as db_name, schema,object_name,object_type,grantor,grantee,privilege_type
        ,case
                WHEN  letter_privilege like  '%r*%' and privilege_type = 'SELECT'   then true
                WHEN  letter_privilege like  '%a*%' and privilege_type = 'INSERT'   then true
                WHEN  letter_privilege like  '%w*%' and privilege_type = 'UPDATE'   then true
                WHEN  letter_privilege like  '%d*%' and privilege_type = 'DELETE'  then true
                WHEN  letter_privilege like  '%D*%' and privilege_type = 'TRUNCATE'   then true
                WHEN  letter_privilege like  '%x*%' and privilege_type = 'REFERENCES'  then true
                WHEN  letter_privilege like  '%t*%' and privilege_type = 'TRIGGER'  then true
                WHEN  letter_privilege like  '%C*%' and privilege_type = 'CREATE'   then true
                WHEN  letter_privilege like  '%c*%' and privilege_type = 'CONNECT'   then true
                WHEN  letter_privilege like  '%T*%' and privilege_type = 'TEMPORARY'   then true
                WHEN  letter_privilege like  '%X*%' and privilege_type = 'EXECUTE'   then true
                WHEN  letter_privilege like  '%U*%' and privilege_type = 'USAGE'   then true
                WHEN  letter_privilege like  '%s*%' and privilege_type = 'SET'   then true
                WHEN  letter_privilege like  '%A*%' and privilege_type = 'ALTER SYSTEM'   then true
        else
                false
        end as is_grantable
from
(
        select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,grantee
                        ,letter_privilege
                        ,split_part(privilege_type, ',', generate_series(1, length(privilege_type) - length(replace(privilege_type, ',', '')) + 1))     as privilege_type
        from
        (
                select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,case  when grantee = '' THEN 'PUBLIC' else grantee END as grantee
                        ,letter_privilege
                        ,TRIM(
                                        BOTH ',' FROM
                                        (
                                                CASE  WHEN letter_privilege like '%r%' THEN 'SELECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%a%' THEN 'INSERT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%w%' THEN 'UPDATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%d%' THEN 'DELETE,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%D%' THEN 'TRUNCATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%x%' THEN 'REFERENCES,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%t%' THEN 'TRIGGER,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%C%' THEN 'CREATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%c%' THEN 'CONNECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%T%' THEN 'TEMPORARY,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%X%' THEN 'EXECUTE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%U%' THEN 'USAGE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%s%' THEN 'SET,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%A%' THEN 'ALTER SYSTEM,' ELSE '' END
                                        )
                                ) as privilege_type
                from(
                                SELECT
                                schema
                                ,object_name
                                ,object_type
                                ,split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length( replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 2) AS grantor
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 1) as grantee
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 2) as letter_privilege
                                FROM
                                (
                                /* AQUI VAN LOS ACL DE LOS OBJETOS  */
                                 --- SEQUENCE
                                SELECT
                                nspname as schema
                                ,relname AS object_name
                                ,CASE
                                WHEN relkind= 'r' THEN 'TABLE'
                                WHEN relkind= 'p' THEN 'TABLE'
                                WHEN relkind= 'i' THEN 'INDEX'
                                WHEN relkind= 'S' THEN 'SEQUENCE'
                                WHEN relkind= 'v' THEN 'VIEW'
                                WHEN relkind= 'm' THEN 'MATERIALIZED VIEW'
                                WHEN relkind= 'c' THEN 'type'
                                WHEN relkind= 't' THEN 'TOAST TABLE'
                                WHEN relkind= 'f' THEN 'FOREIGN TABLE'
                                WHEN relkind= 'p' THEN 'PARTITIONED FOREIGN'
                                WHEN relkind= 'I' THEN 'PARTITIONED INDEX'
                                ELSE 'other'
                                END AS object_type
                                , relacl  AS relacl
                                FROM pg_class as cl
                                left join pg_type as pty on  cl.oid = pty.typrelid
                                left join pg_namespace as nc on   cl.relnamespace= nc.oid
                                 WHERE relacl is not null and not nspname in( 'information_schema','pg_catalog','pg_toast')  and not nspname ilike 'pg_temp%'
                                 and relkind in('S')
                                )  as v
                        ) as a
        ) as a
) as a
where  not grantee in('postgres','PUBLIC')
                and pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_seq_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        9.29,
        'PG 8.0-9.2: Privilegios otorgados sobre secuencias (fun_weekly_task)'
    ),

    -- [5/10] privileges_gran_fun_sequences (PG 9.30 - 18.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_fun_sequences',
$q_priv_seq_v93$
---- PERMISOS DE SEQUENCE   ------

SELECT
current_database() as db_name
 ,r.rolname AS grantor
 ,e.rolname AS grantee
 ,'SEQUENCE' as  type
 ,nspname as schema
 ,relname as object_name
,privilege_type
,is_grantable
FROM pg_class as cl
LEFT JOIN pg_namespace as nm ON cl.relnamespace = nm.oid
JOIN LATERAL (SELECT *
FROM aclexplode(relacl) AS x) a
  ON true
 JOIN pg_authid e
  ON a.grantee = e.oid
JOIN pg_authid r
  ON a.grantor = r.oid

WHERE relkind = 'S'
  AND relacl is not null
  AND not nspname ilike 'pg_%'
  AND e.rolname != 'postgres'
  AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_seq_v93$,
        'DATABASE',
        0,
        0,
        NULL,
        9.30,
        18.99,
        'PG 9.3-18.x: Privilegios otorgados sobre secuencias via aclexplode (fun_weekly_task)'
    ),

    -- [6/10] privileges_gran_fun_types (PG 8.00 - 9.29)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_fun_types',
$q_priv_typ_v8$
select
         current_database() as db_name, schema,object_name,object_type,grantor,grantee,privilege_type
        ,case
                WHEN  letter_privilege like  '%r*%' and privilege_type = 'SELECT'   then true
                WHEN  letter_privilege like  '%a*%' and privilege_type = 'INSERT'   then true
                WHEN  letter_privilege like  '%w*%' and privilege_type = 'UPDATE'   then true
                WHEN  letter_privilege like  '%d*%' and privilege_type = 'DELETE'  then true
                WHEN  letter_privilege like  '%D*%' and privilege_type = 'TRUNCATE'   then true
                WHEN  letter_privilege like  '%x*%' and privilege_type = 'REFERENCES'  then true
                WHEN  letter_privilege like  '%t*%' and privilege_type = 'TRIGGER'  then true
                WHEN  letter_privilege like  '%C*%' and privilege_type = 'CREATE'   then true
                WHEN  letter_privilege like  '%c*%' and privilege_type = 'CONNECT'   then true
                WHEN  letter_privilege like  '%T*%' and privilege_type = 'TEMPORARY'   then true
                WHEN  letter_privilege like  '%X*%' and privilege_type = 'EXECUTE'   then true
                WHEN  letter_privilege like  '%U*%' and privilege_type = 'USAGE'   then true
                WHEN  letter_privilege like  '%s*%' and privilege_type = 'SET'   then true
                WHEN  letter_privilege like  '%A*%' and privilege_type = 'ALTER SYSTEM'   then true
        else
                false
        end as is_grantable
from
(
        select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,grantee
                        ,letter_privilege
                        ,split_part(privilege_type, ',', generate_series(1, length(privilege_type) - length(replace(privilege_type, ',', '')) + 1))     as privilege_type
        from
        (
                select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,case  when grantee = '' THEN 'PUBLIC' else grantee END as grantee
                        ,letter_privilege
                        ,TRIM(
                                        BOTH ',' FROM
                                        (
                                                CASE  WHEN letter_privilege like '%r%' THEN 'SELECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%a%' THEN 'INSERT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%w%' THEN 'UPDATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%d%' THEN 'DELETE,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%D%' THEN 'TRUNCATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%x%' THEN 'REFERENCES,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%t%' THEN 'TRIGGER,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%C%' THEN 'CREATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%c%' THEN 'CONNECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%T%' THEN 'TEMPORARY,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%X%' THEN 'EXECUTE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%U%' THEN 'USAGE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%s%' THEN 'SET,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%A%' THEN 'ALTER SYSTEM,' ELSE '' END
                                        )
                                ) as privilege_type
                from(
                                SELECT
                                schema
                                ,object_name
                                ,object_type
                                ,split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length( replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 2) AS grantor
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 1) as grantee
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 2) as letter_privilege
                                FROM
                                (
                                /* AQUI VAN LOS ACL DE LOS OBJETOS  */
                                 --- types
                                        SELECT
                                        nspname as schema
                                        ,relname AS object_name
                                        ,CASE
                                        WHEN relkind= 'r' THEN 'TABLE'
                                        WHEN relkind= 'p' THEN 'TABLE'
                                        WHEN relkind= 'i' THEN 'INDEX'
                                        WHEN relkind= 'S' THEN 'SEQUENCE'
                                        WHEN relkind= 'v' THEN 'VIEW'
                                        WHEN relkind= 'm' THEN 'MATERIALIZED VIEW'
                                        WHEN relkind= 'c' THEN 'type'
                                        WHEN relkind= 't' THEN 'TOAST TABLE'
                                        WHEN relkind= 'f' THEN 'FOREIGN TABLE'
                                        WHEN relkind= 'p' THEN 'PARTITIONED FOREIGN'
                                        WHEN relkind= 'I' THEN 'PARTITIONED INDEX'
                                        ELSE 'other'
                                        END AS object_type
                                        , relacl  AS relacl
                                        FROM pg_class as cl
                                        left join pg_type as pty on  cl.oid = pty.typrelid
                                        left join pg_namespace as nc on   cl.relnamespace= nc.oid
                                         WHERE  relacl is not null and not nspname in( 'information_schema','pg_catalog','pg_toast')  and not nspname ilike 'pg_temp%' and
                                         relkind in('c')
                                )  as v
                        ) as a
        ) as a
) as a
where  not grantee in('postgres','PUBLIC')
                and pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_typ_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        9.29,
        'PG 8.0-9.2: Privilegios otorgados sobre tipos definidos por el usuario (fun_weekly_task)'
    ),

    -- [7/10] privileges_gran_fun_types (PG 9.30 - 18.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_fun_types',
$q_priv_typ_v93$
------ VER PERMISOS DE LOS TYPES -------
select
        current_database() as db_name
        ,r.rolname AS grantor
        ,e.rolname AS grantee
        ,'TYPE' AS type
        ,nsp.nspname esquema
        ,typname as object_name
        ,privilege_type
        ,is_grantable
from pg_type as pgt
left JOIN pg_namespace nsp ON pgt.typnamespace = nsp.oid
JOIN LATERAL (SELECT *
                                FROM aclexplode(typacl) AS x) a
                  ON true
                 JOIN pg_authid e
                  ON a.grantee = e.oid
                JOIN pg_authid r
                  ON a.grantor = r.oid

where  typacl is not null
AND not nspname ilike 'pg_%'
AND not nspname in('pg_catalog','information_schema')
AND e.rolname != 'postgres'
AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_typ_v93$,
        'DATABASE',
        0,
        0,
        NULL,
        9.30,
        18.99,
        'PG 9.3-18.x: Privilegios otorgados sobre tipos via aclexplode (fun_weekly_task)'
    ),

    -- [8/10] privileges_gran_schemas (PG 8.00 - 9.29)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_schemas',
$q_priv_sch_v8$
select
         current_database() as db_name, schema,object_name,object_type,grantor,grantee,privilege_type
        ,case
                WHEN  letter_privilege like  '%r*%' and privilege_type = 'SELECT'   then true
                WHEN  letter_privilege like  '%a*%' and privilege_type = 'INSERT'   then true
                WHEN  letter_privilege like  '%w*%' and privilege_type = 'UPDATE'   then true
                WHEN  letter_privilege like  '%d*%' and privilege_type = 'DELETE'  then true
                WHEN  letter_privilege like  '%D*%' and privilege_type = 'TRUNCATE'   then true
                WHEN  letter_privilege like  '%x*%' and privilege_type = 'REFERENCES'  then true
                WHEN  letter_privilege like  '%t*%' and privilege_type = 'TRIGGER'  then true
                WHEN  letter_privilege like  '%C*%' and privilege_type = 'CREATE'   then true
                WHEN  letter_privilege like  '%c*%' and privilege_type = 'CONNECT'   then true
                WHEN  letter_privilege like  '%T*%' and privilege_type = 'TEMPORARY'   then true
                WHEN  letter_privilege like  '%X*%' and privilege_type = 'EXECUTE'   then true
                WHEN  letter_privilege like  '%U*%' and privilege_type = 'USAGE'   then true
                WHEN  letter_privilege like  '%s*%' and privilege_type = 'SET'   then true
                WHEN  letter_privilege like  '%A*%' and privilege_type = 'ALTER SYSTEM'   then true
        else
                false
        end as is_grantable
from
(
        select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,grantee
                        ,letter_privilege
                        ,split_part(privilege_type, ',', generate_series(1, length(privilege_type) - length(replace(privilege_type, ',', '')) + 1))     as privilege_type
        from
        (
                select
                        schema
                        ,object_name
                        ,object_type
                        ,grantor
                        ,case  when grantee = '' THEN 'PUBLIC' else grantee END as grantee
                        ,letter_privilege
                        ,TRIM(
                                        BOTH ',' FROM
                                        (
                                                CASE  WHEN letter_privilege like '%r%' THEN 'SELECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%a%' THEN 'INSERT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%w%' THEN 'UPDATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%d%' THEN 'DELETE,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%D%' THEN 'TRUNCATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%x%' THEN 'REFERENCES,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%t%' THEN 'TRIGGER,'ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%C%' THEN 'CREATE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%c%' THEN 'CONNECT,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%T%' THEN 'TEMPORARY,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%X%' THEN 'EXECUTE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%U%' THEN 'USAGE,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%s%' THEN 'SET,' ELSE '' END ||
                                                CASE  WHEN letter_privilege like '%A%' THEN 'ALTER SYSTEM,' ELSE '' END
                                        )
                                ) as privilege_type
                from(
                                SELECT
                                schema
                                ,object_name
                                ,object_type
                                ,split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length( replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 2) AS grantor
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 1) as grantee
                                ,split_part(split_part( split_part(array_to_string(relacl , ',') , ',', generate_series(1, length(array_to_string(relacl , ',') ) - length(replace(array_to_string(relacl , ',') , ',', '')) + 1))  , '/', 1), '=', 2) as letter_privilege
                                FROM
                                (
                                /* AQUI VAN LOS ACL DE LOS OBJETOS  */
                                  ---- ESQUEMAS
                                select null as schema, nspname as object_name, 'SCHEMA' as object_type, nspacl  AS relacl FROM pg_namespace where not nspname in( 'information_schema','pg_catalog') and nspacl is not null
                                )  as v
                        ) as a
        ) as a
) as a
where  not grantee in('postgres','PUBLIC')
                and pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_sch_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        9.29,
        'PG 8.0-9.2: Privilegios otorgados sobre esquemas (fun_weekly_task)'
    ),

    -- [9/10] privileges_gran_schemas (PG 9.30 - 18.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_schemas',
$q_priv_sch_v93$
---- PERMISOS DE ESCHEMAS  ----

SELECT
current_database() as db_name ,
r.rolname AS grantor,
 e.rolname AS grantee,
 'SCHEMA' as type,
 null,
 nspname as   object_name,
 privilege_type,
 is_grantable
FROM pg_namespace
JOIN LATERAL (SELECT *
FROM aclexplode(nspacl) AS x) a
  ON true
JOIN pg_authid e
  ON a.grantee = e.oid
JOIN pg_authid r
  ON a.grantor = r.oid
   WHERE   not nspname ilike 'pg_%'   and e.rolname != 'postgres'
        AND pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_sch_v93$,
        'DATABASE',
        0,
        0,
        NULL,
        9.30,
        18.99,
        'PG 9.3-18.x: Privilegios otorgados sobre esquemas via aclexplode (fun_weekly_task)'
    ),

    -- [10/10] privileges_gran_tb_vs (PG 8.00 - 18.99)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'),
        'privileges_gran_tb_vs',
$q_priv_tbvs$
 select
                        current_database() as db_name
            ,a.grantor
            ,grantee
            ,table_type  as type
            ,a.table_schema as schema_name
            ,a.table_name as object_name
            ,privilege_type
            ,case when is_grantable = 'NO'::varchar then false else true end as is_grantable
        from information_schema.table_privileges as a
        left join  information_schema.tables as b on a.table_name=b.table_name
        where not grantee in('PUBLIC','postgres')
                and pg_catalog.set_config('client_encoding', current_setting('server_encoding'), true) is not null
$q_priv_tbvs$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        18.99,
        'PG 8.0-18.x: Privilegios otorgados sobre tablas y vistas (fun_weekly_task)'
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

-- 5. Registrar Agenda Semanal (fun_weekly_task -> WEEKLY) para las 10 consultas de privileges_gran
DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name = 'POSTGRESQL'
      AND q.id_target_table = (
          SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'
      )
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT
    q.id_query,
    s.id_schedule,
    'INCLUDE',
    NULL,
    10,
    'Migración fun_weekly_task: ' || q.query_name || ' (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'WEEKLY'
WHERE d.name = 'POSTGRESQL'
  AND q.id_target_table = (
      SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'privileges_gran'
  );

-- 6. Auditoría Rápida Post-Migración
SELECT q.id_query, d.name AS dbms, q.query_name, q.lvl_exec, q.min_version, q.max_version,
       s.schedule_code, tt.target_schema || '.' || tt.target_table AS tabla_destino
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d            ON d.id_dbms = q.id_dbms
JOIN fdw.cat_target_tables tt  ON tt.id_target_table = q.id_target_table
LEFT JOIN fdw.cat_query_schedules qs ON qs.id_query = q.id_query
LEFT JOIN fdw.cat_schedules s        ON s.id_schedule = qs.id_schedule
WHERE tt.target_schema = 'psql' AND tt.target_table = 'privileges_gran'
ORDER BY q.query_name, q.min_version;