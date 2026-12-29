#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/../agent.env" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/../agent.env"
fi

PG_HOST="${PG_HOST:-127.0.0.1}"
PG_PORT="${PG_PORT:-5432}"
PG_DB="${PG_DB:-db_test}"
PG_USER="${PG_USER:-svc_os_agent}"
SERVER_ID="${SERVER_ID:-1}"

# ------------------------------------------------------------------------------
# 1. CPU real (delta de 1 segundo en /proc/stat) + Load Average + Procesos
# ------------------------------------------------------------------------------
read -r _ u1 n1 s1 i1 w1 q1 sq1 _ < /proc/stat
sleep 1
read -r _ u2 n2 s2 i2 w2 q2 sq2 _ < /proc/stat

read -r CPU_USAGE_PCT CPU_IOWAIT_PCT < <(awk -v u1="$u1" -v n1="$n1" -v s1="$s1" -v i1="$i1" -v w1="$w1" -v q1="$q1" -v sq1="$sq1" \
                                              -v u2="$u2" -v n2="$n2" -v s2="$s2" -v i2="$i2" -v w2="$w2" -v q2="$q2" -v sq2="$sq2" '
BEGIN {
    t1 = u1 + n1 + s1 + i1 + w1 + q1 + sq1;
    t2 = u2 + n2 + s2 + i2 + w2 + q2 + sq2;
    dt = t2 - t1;
    if (dt <= 0) { print "0.00 0.00"; exit }
    idle = (i2 - i1);
    iow  = (w2 - w1);
    used = dt - idle - iow;
    printf "%.2f %.2f\n", (used * 100.0 / dt), (iow * 100.0 / dt);
}')

read -r LOAD_1M LOAD_5M LOAD_15M _ < /proc/loadavg

TOTAL_PROCS="$(ps -eo stat= | wc -l | tr -d ' ')"
RUNNING_PROCS="$(ps -eo stat= | awk '/^R/{c++} END{print c+0}')"
ZOMBIE_PROCS="$(ps -eo stat= | awk '/^Z/{c++} END{print c+0}')"

# ------------------------------------------------------------------------------
# 2. Memoria RAM y Swap desde /proc/meminfo (usa MemAvailable, no solo MemFree)
# ------------------------------------------------------------------------------
read -r MEM_TOTAL_MB MEM_AVAIL_MB MEM_USED_MB MEM_USE_PCT SWAP_TOTAL_MB SWAP_USED_MB < <(awk '
/^MemTotal:/     { mt = $2 }
/^MemAvailable:/ { ma = $2 }
/^SwapTotal:/    { st = $2 }
/^SwapFree:/     { sf = $2 }
END {
    mu = mt - ma;
    mp = (mt > 0) ? (mu * 100.0 / mt) : 0;
    su = st - sf;
    printf "%d %d %d %.2f %d %d\n", mt/1024, ma/1024, mu/1024, mp, st/1024, su/1024;
}' /proc/meminfo)

RES_PAYLOAD=$(printf '[{"load_1m":%s,"load_5m":%s,"load_15m":%s,"cpu_usage_pct":%s,"cpu_iowait_pct":%s,"mem_total_mb":%s,"mem_used_mb":%s,"mem_available_mb":%s,"mem_use_pct":%s,"swap_total_mb":%s,"swap_used_mb":%s,"total_procs":%s,"running_procs":%s,"zombie_procs":%s}]' \
    "$LOAD_1M" "$LOAD_5M" "$LOAD_15M" "$CPU_USAGE_PCT" "$CPU_IOWAIT_PCT" \
    "$MEM_TOTAL_MB" "$MEM_USED_MB" "$MEM_AVAIL_MB" "$MEM_USE_PCT" \
    "$SWAP_TOTAL_MB" "$SWAP_USED_MB" \
    "$TOTAL_PROCS" "$RUNNING_PROCS" "$ZOMBIE_PROCS")

psql -v ON_ERROR_STOP=1 \
     -h "$PG_HOST" \
     -p "$PG_PORT" \
     -U "$PG_USER" \
     -d "$PG_DB" \
     -c "CALL fdw.sp_ingest_agent_payload(${SERVER_ID}, 'psql', 'os_resources', '${RES_PAYLOAD}'::jsonb);"

# ------------------------------------------------------------------------------
# 3. I/O Lectura y Escritura de discos
#    Prioridad 1: iostat (si sysstat está instalado)
#    Prioridad 2: /proc/diskstats nativo del kernel (delta de 1s, cero dependencias)
# ------------------------------------------------------------------------------
IO_PAYLOAD="["
FIRST=1

if command -v iostat >/dev/null 2>&1; then
    IO_STREAM=$(LC_ALL=C iostat -dx 1 2 | awk '
        /^Device/ { block++; next }
        block == 2 && NF >= 14 {
            if ($1 ~ /^(loop|ram|sr)/) next;
            printf "%s,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f\n", $1, $2+0, $8+0, $3+0, $9+0, $6+0, $NF+0
        }')
else
    # Fallback nativo sin sysstat: lee /proc/diskstats en t1 y t2 (delta de 1 segundo)
    # Campos estándar Linux: $3=dev, $4=reads, $6=sectors_read, $7=read_ms, $8=writes, $10=sectors_written, $11=write_ms, $13=io_ms
    # 1 sector = 512 bytes -> /2 para convertir a KB
    DISK_T1=$(cat /proc/diskstats)
    sleep 1
    DISK_T2=$(cat /proc/diskstats)

    IO_STREAM=$(awk '
        NR == FNR {
            if ($3 ~ /^(loop|ram|sr|fd)/) next;
            r[$3]=$4; rs[$3]=$6; rt[$3]=$7;
            w[$3]=$8; ws[$3]=$10; wt[$3]=$11;
            it[$3]=$13;
            next;
        }
        {
            d = $3;
            if (!(d in r)) next;
            # Ignorar particiones si no hay actividad o dejar discos físicos y dm-*
            dr  = $4  - r[d];
            dw  = $8  - w[d];
            drs = $6  - rs[d];
            dws = $10 - ws[d];
            drt = $7  - rt[d];
            dwt = $11 - wt[d];
            dit = $13 - it[d];
            total_ios = dr + dw;
            await = (total_ios > 0) ? ((drt + dwt) / total_ios) : 0;
            util  = dit / 10.0;
            if (util > 100) util = 100;
            printf "%s,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f\n", d, dr+0, dw+0, drs/2.0, dws/2.0, await, util;
        }
    ' <(printf '%s\n' "$DISK_T1") <(printf '%s\n' "$DISK_T2"))
fi

while IFS=, read -r dev rps wps rkb wkb await util; do
    [[ -z "${dev}" ]] && continue
    [[ $FIRST -eq 0 ]] && IO_PAYLOAD+=","
    FIRST=0

    IO_PAYLOAD+=$(printf '{"disk_name":"%s","reads_per_sec":%s,"writes_per_sec":%s,"read_kb_per_sec":%s,"write_kb_per_sec":%s,"await_ms":%s,"util_pct":%s}' \
        "$dev" "$rps" "$wps" "$rkb" "$wkb" "$await" "$util")
done < <(printf '%s\n' "${IO_STREAM:-}")

IO_PAYLOAD+="]"

if [[ "$IO_PAYLOAD" != "[]" ]]; then
    psql -v ON_ERROR_STOP=1 \
         -h "$PG_HOST" \
         -p "$PG_PORT" \
         -U "$PG_USER" \
         -d "$PG_DB" \
         -c "CALL fdw.sp_ingest_agent_payload(${SERVER_ID}, 'psql', 'os_disk_io', '${IO_PAYLOAD}'::jsonb);"
fi