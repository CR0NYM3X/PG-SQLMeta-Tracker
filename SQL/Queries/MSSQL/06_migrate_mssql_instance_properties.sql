-- =========================================================================================
-- ARCHIVO 6/10: mssql.instance_properties (SQL Server 10.00 -> 17.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'mssql',
    'instance_properties',
    TRUE,
    TRUE,
    'MSSQL: Inventario diario de SERVERPROPERTY, edición, build, rutas por defecto y características instaladas (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'instance_properties'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'version_',                   'TEXT'),
    (2,  'os_version',                 'VARCHAR(255)'),
    (3,  'machinename',                'VARCHAR(255)'),
    (4,  'servername',                 'VARCHAR(255)'),
    (5,  'instance',                   'VARCHAR(255)'),
    (6,  'collation_',                 'VARCHAR(255)'),
    (7,  'isclustered',                'INTEGER'),
    (8,  'computernamephysicalnetbios','VARCHAR(255)'),
    (9,  'edition',                    'VARCHAR(255)'),
    (10, 'productlevel',               'VARCHAR(255)'),
    (11, 'productupdatelevel',         'VARCHAR(255)'),
    (12, 'productversion',             'VARCHAR(255)'),
    (13, 'productmajorversion',        'INTEGER'),
    (14, 'productminorversion',        'INTEGER'),
    (15, 'productbuild',               'INTEGER'),
    (16, 'productbuildtype',           'VARCHAR(255)'),
    (17, 'productupdatereference',     'VARCHAR(255)'),
    (18, 'processid',                  'INTEGER'),
    (19, 'isfulltextinstalled',        'INTEGER'),
    (20, 'isintegratedsecurityonly',   'INTEGER'),
    (21, 'filestreamconfiguredlevel',  'INTEGER'),
    (22, 'ishadrenabled',              'INTEGER'),
    (23, 'hadrmanagerstatus',          'INTEGER'),
    (24, 'instancedefaultdatapath',    'VARCHAR(255)'),
    (25, 'instancedefaultlogpath',     'VARCHAR(255)'),
    (26, 'instancedefaultbackuppath',  'VARCHAR(255)'),
    (27, 'build_clr_version',          'VARCHAR(255)'),
    (28, 'isxtpsupported',             'INTEGER'),
    (29, 'ispolybaseinstalled',        'INTEGER'),
    (30, 'isrservicesinstalled',       'INTEGER'),
    (31, 'resourcelastupdatedatetime', 'TIMESTAMP'),
    (32, 'cluster_big_data',           'INTEGER'),
    (33, 'sql_express',                'INTEGER'),
    (34, 'issingleuser',               'INTEGER')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'mssql' AND t.target_table = 'instance_properties';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'mssql',
    p_target_table  => 'instance_properties',
    p_verbose       => FALSE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name IN ('MSSQL', 'SQLSERVER') LIMIT 1),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'mssql' AND target_table = 'instance_properties'),
    'instance_properties',
$q_mssql_inst$
select

@@version as [version_],
substring(@@version,charindex('windows server', @@version),charindex('<x64>', @@version) - charindex('windows server', @@version) + 5) as [os_version],
cast(serverproperty('machinename') as varchar) as [machinename],
cast(serverproperty('servername') as varchar) as [servername],
cast(serverproperty('instancename') as varchar) as [instance],
cast(serverproperty('collation') as varchar) as [collation_],
cast(serverproperty('isclustered') as int) as [isclustered],
cast(serverproperty('computernamephysicalnetbios') as varchar) as [computernamephysicalnetbios],
cast(serverproperty('edition') as varchar) as [edition],
cast(serverproperty('productlevel')  as varchar) as [productlevel],
cast(serverproperty('productupdatelevel')   as varchar) as [productupdatelevel],
cast(serverproperty('productversion')  as varchar) as [productversion],
cast(serverproperty('productmajorversion') as int)  as [productmajorversion],
cast(serverproperty('productminorversion')  as int) as [productminorversion],
cast(serverproperty('productbuild')  as int) as [productbuild],
cast(serverproperty('ProductBuild') as varchar)  as [productbuildtype],
cast(serverproperty('productupdatereference') as varchar)  as [productupdatereference],
cast(serverproperty('processid')  as int) as [processid],
cast(serverproperty('isfulltextinstalled')  as int) as [isfulltextinstalled],
cast(serverproperty('isintegratedsecurityonly')  as int) as [isintegratedsecurityonly],
cast(serverproperty('filestreamconfiguredlevel') as int)  as [filestreamconfiguredlevel],
cast(serverproperty('ishadrenabled') as int)  as [ishadrenabled],
cast(serverproperty('hadrmanagerstatus')  as int) as [hadrmanagerstatus],
cast(serverproperty('instancedefaultdatapath')  as varchar) as [instancedefaultdatapath],
cast(serverproperty('instancedefaultlogpath') as varchar)  as [instancedefaultlogpath],
cast(serverproperty('instancedefaultbackuppath') as varchar)  as [instancedefaultbackuppath],
cast(serverproperty('buildclrversion') as varchar)  as [build_clr_version],
cast(serverproperty('isxtpsupported') as int)  as [isxtpsupported],
cast(serverproperty('ispolybaseinstalled')  as int) as [ispolybaseinstalled],
cast(serverproperty('isadvancedanalyticsinstalled')  as int) as [isrservicesinstalled],
cast(serverproperty('resourcelastupdatedatetime') as varchar)  as [resourcelastupdatedatetime],
cast(serverproperty('isbigdatacluster') as int)  as [cluster_big_data],
cast(serverproperty('islocaldb') as int)  as [sql_express] ,
cast(serverproperty('issingleuser')  as int) as [issingleuser];
$q_mssql_inst$,
    'SERVER',
    0,
    0,
    NULL,
    10.00,
    17.99,
    'MSSQL 2008-2025: Propiedades detalladas de instancia SERVERPROPERTY (fun_daily_task)'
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

DELETE FROM fdw.cat_query_schedules
WHERE id_query IN (
    SELECT q.id_query FROM fdw.cat_queries q JOIN fdw.cat_dbms d ON d.id_dbms = q.id_dbms
    WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'instance_properties'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task MSSQL: instance_properties (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name IN ('MSSQL', 'SQLSERVER') AND q.query_name = 'instance_properties';