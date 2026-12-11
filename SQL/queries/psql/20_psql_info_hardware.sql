-- =========================================================================================
-- ARCHIVO 1/7: psql.info_hardware (PG 11.00 -> 18.99 | DAILY | SERVER-level)
-- =========================================================================================

INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, keep_latest_snapshot, description)
VALUES (
    'psql',
    'info_hardware',
    TRUE,
    TRUE,
    'PG: Inventario diario de hardware, CPU, RAM, SO, zona horaria y estado NTP del host (SERVER-level)'
)
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned       = EXCLUDED.is_partitioned,
    keep_latest_snapshot = EXCLUDED.keep_latest_snapshot,
    description          = EXCLUDED.description,
    is_active            = TRUE;

DELETE FROM fdw.cat_target_columns
WHERE id_target_table = (
    SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'info_hardware'
);

INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1,  'hostname',         'VARCHAR(255)'),
    (2,  'model_so',         'VARCHAR(255)'),
    (3,  'architecture',     'VARCHAR(25)'),
    (4,  'mem_ram_kb',       'INTEGER'),
    (5,  'model_cpu',        'VARCHAR(255)'),
    (6,  'cnt_cpu_physical', 'INTEGER'),
    (7,  'cnt_cpu_logical',  'INTEGER'),
    (8,  'cnt_core',         'INTEGER'),
    (9,  'cache_size_kb',    'INTEGER'),
    (10, 'uptime',           'VARCHAR(255)'),
    (11, 'time_zone',        'VARCHAR(255)'),
    (12, 'local_time',       'VARCHAR(255)'),
    (13, 'ntp_service',      'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'psql' AND t.target_table = 'info_hardware';

SELECT * FROM fdw.fn_provision_target_table(
    p_target_schema => 'psql',
    p_target_table  => 'info_hardware',
    p_verbose       => TRUE
);

INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec,
    fetch_batch_size, fetch_delay_ms, process_timeout_sec,
    min_version, max_version, description
)
VALUES (
    (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
    (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'psql' AND target_table = 'info_hardware'),
    'info_hardware',
$q_hw_v11$
-- 1. ESTRUCTURA DE LA TABLA TEMPORAL (13 COLUMNAS SOLICITADAS)
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS tmp_info_harward_1;

CREATE TEMPORARY TABLE tmp_info_harward_1 (
    hostname          VARCHAR(255),
    model_so          VARCHAR(255),
    architecture      VARCHAR(25),
    mem_ram_kb        INT,
    model_cpu         VARCHAR(255),
    cnt_cpu_physical  INT,
    cnt_cpu_logical   INT,
    cnt_core          INT,
    cache_size_kb     INT,
    uptime            VARCHAR(255),
    time_zone         VARCHAR(255),
    local_time        VARCHAR(255),
    ntp_service       VARCHAR(255)
);

-- 2. EXTRACCIÓN Y CARGA MEDIANTE BASH PURO (COPY PROGRAM)
-- ----------------------------------------------------------------------------
COPY tmp_info_harward_1 FROM PROGRAM $$
/bin/bash -c '
# Exportamos el PATH estándar por protección de entorno
export PATH=$PATH:/usr/bin:/bin:/usr/sbin:/sbin

# --- A. DATOS DE HOST Y SISTEMA ---
H_NAME=$(hostname 2>/dev/null)

if [ -f /etc/redhat-release ]; then
    M_SO=$(< /etc/redhat-release)
else
    M_SO="Linux-Generic"
fi
M_SO=${M_SO//,/-}               # Sustitución nativa de comas por guiones

ARCH=$(uname -m 2>/dev/null)

# --- B. MEMORIA RAM ---
MEM=""
if [ -f /proc/meminfo ]; then
    while read -r line; do
        if [[ "$line" == MemTotal:* ]]; then
            MEM=${line//[^0-9]/} # Extrae dígitos numéricos únicamente
            break
        fi
    done < /proc/meminfo
fi
MEM=${MEM:-0}

# --- C. PROCESADOR Y CACHÉ ---
M_CPU=""
PHYS_LIST=""
LOGI=0
CORE_VAL=""
CACHE_VAL=""

if [ -f /proc/cpuinfo ]; then
    while read -r line; do
        case "$line" in
            "model name"*)
                if [ -z "$M_CPU" ]; then
                    M_CPU=${line#*:}
                    M_CPU="${M_CPU#"${M_CPU%%[![:space:]]*}"}" # Clean leading spaces
                    M_CPU=${M_CPU//,/-}
                fi
                ;;
            "processor"*)
                ((LOGI++))
                ;;
            "physical id"*)
                id_val=${line#*:}
                id_val="${id_val#"${id_val%%[![:space:]]*}"}"
                PHYS_LIST="$PHYS_LIST $id_val"
                ;;
            "cpu cores"*)
                if [ -z "$CORE_VAL" ]; then
                    CORE_VAL=${line#*:}
                    CORE_VAL=${CORE_VAL//[^0-9]/}
                fi
                ;;
            "cache size"*)
                if [ -z "$CACHE_VAL" ]; then
                    CACHE_VAL=${line#*:}
                    CACHE_VAL=${CACHE_VAL//[^0-9]/}
                fi
                ;;
        esac
    done < /proc/cpuinfo
fi

M_CPU=${M_CPU:-"Generic CPU"}

# Conteo de sockets físicos
PHYS=0
UNIQUE_PHYS=""
for id in $PHYS_LIST; do
    case " $UNIQUE_PHYS " in
        *" $id "*) ;;
        *) UNIQUE_PHYS="$UNIQUE_PHYS $id" ; ((PHYS++)) ;;
    esac
done
[ "$PHYS" -eq 0 ] && PHYS=1
[ "$LOGI" -eq 0 ] && LOGI=1

CORE=${CORE_VAL:-1}
CACHE=${CACHE_VAL:-0}          # Sanitización contra sintaxis inválida en INTEGER

# --- D. UPTIME Y TIMEDATECTL ---
UP=$(uptime 2>/dev/null)
UP=${UP//,/-}

TZ="N/A"
LTIME="N/A"
NTP="N/A"

if command -v timedatectl >/dev/null 2>&1; then
    while IFS= read -r line; do
        case "$line" in
            *"Time zone:"*)
                val=${line#*:}
                val=${val//,/-}
                TZ="${val#"${val%%[![:space:]]*}"}"
                ;;
            *"Local time:"*)
                val=${line#*:}
                val=${val//,/-}
                LTIME="${val#"${val%%[![:space:]]*}"}"
                ;;
            *"NTP service:"*)
                val=${line#*:}
                val=${val//,/-}
                NTP="${val#"${val%%[![:space:]]*}"}"
                ;;
        esac
    done < <(timedatectl 2>/dev/null)
fi

# --- E. GENERACIÓN DE FILA EN FORMATO CSV LIMPIO (13 CAMPOS) ---
echo "$H_NAME,$M_SO,$ARCH,$MEM,$M_CPU,$PHYS,$LOGI,$CORE,$CACHE,$UP,$TZ,$LTIME,$NTP"
'
$$ WITH (FORMAT CSV);

-- 3. RETORNO DE INFORMACIÓN (13 COLUMNAS EXACTAS)
-- ----------------------------------------------------------------------------
SELECT
    hostname,
    model_so,
    architecture,
    mem_ram_kb,
    model_cpu,
    cnt_cpu_physical,
    cnt_cpu_logical,
    cnt_core,
    cache_size_kb,
    uptime,
    time_zone,
    local_time,
    ntp_service
FROM tmp_info_harward_1;
$q_hw_v11$,
    'SERVER',
    0,
    0,
    NULL,
    11.00,
    18.99,
    'PG 11-18.x: Inventario diario de hardware y S.O. remoto via COPY PROGRAM (fun_daily_task)'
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
    WHERE d.name = 'POSTGRESQL' AND q.query_name = 'info_hardware'
);

INSERT INTO fdw.cat_query_schedules (id_query, id_schedule, rule_type, db_name, priority, description)
SELECT q.id_query, s.id_schedule, 'INCLUDE', NULL, 10,
       'Migración fun_daily_task: info_hardware (' || q.min_version || ' - ' || q.max_version || ')'
FROM fdw.cat_queries q
JOIN fdw.cat_dbms d      ON d.id_dbms = q.id_dbms
JOIN fdw.cat_schedules s ON s.schedule_code = 'DAILY'
WHERE d.name = 'POSTGRESQL' AND q.query_name = 'info_hardware';