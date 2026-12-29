-- =========================================================================================
-- ARCHIVO 6/6: psql.sizes_disks (PG 8.00-10.99 DATABASE + PG 11.00-18.99 SERVER | DAILY)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'sizes_disks',
    TRUE,
    TRUE,
    'PG: Monitoreo diario de capacidad, espacio usado, disponible y porcentaje de discos en GB'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'sizes_disks'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'size',           'INTEGER'),
    (2, 'used',           'INTEGER'),
    (3, 'avail',          'INTEGER'),
    (4, 'use_percentage', 'INTEGER'),
    (5, 'disk_name',      'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'sizes_disks';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'sizes_disks',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES
    -- Registro 6: sizes_disks_local (PG 8.00 - 10.99 | DATABASE)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'sizes_disks'),
        'sizes_disks_local',
$q_disks_v8$
select
size
,used
,avail
,use_percentage
,disk_name
from  sizes_disks;
$q_disks_v8$,
        'DATABASE',
        0,
        0,
        NULL,
        8.00,
        10.99,
        'PG 8.0-10.x: Lectura de vista/tabla local sizes_disks (fun_daily_task)'
    ),

    -- Registro 7: sizes_disks_psql (PG 11.00 - 18.99 | SERVER)
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'sizes_disks'),
        'sizes_disks_psql',
$q_disks_v11$
  -- Se manda eliminar primero por los servidores que tiene pgbouncer
        DROP TABLE IF EXISTS tmp_size_disk_1;

        create temporary table  tmp_size_disk_1
        (
                size varchar(255),
                used varchar(255) ,
                avail varchar(255) ,
                use_percentage varchar(255),
                disk_name varchar(255)
        );

        COPY tmp_size_disk_1 from  PROGRAM $$  df -lhBG  | grep -v -Ei "Filesystem|S.ficheros" | sed "s/G//g; s/%//g; s/^/#/"  | awk '{print $2 , ",", $3 , ",", $4,  ",", $5,",",   $6}'    | sed -e "s/ //g" $$  WITH (FORMAT CSV);

        select  * from tmp_size_disk_1;
$q_disks_v11$,
        'SERVER',
        0,
        0,
        NULL,
        11.00,
        18.99,
        'PG 11-18.x: Extracción diaria de uso de discos en GB via COPY PROGRAM df -lhBG (fun_daily_task)'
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
    WHERE d.name = 'POSTGRESQL'
      AND q.id_target_table = (
          SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'sizes_disks'
      )
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task: ' || q.query_name || ' (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL'
  AND q.id_target_table = (
      SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'sizes_disks'
  );