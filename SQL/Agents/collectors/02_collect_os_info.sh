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

# Helper para escapar comillas/barras en JSON sin depender de jq
json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\n'
}

HOSTNAME_VAL="$(hostname -f 2>/dev/null || hostname)"
OS_NAME="unknown"
OS_VERSION="unknown"
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_NAME="${PRETTY_NAME:-${NAME:-unknown}}"
    OS_VERSION="${VERSION_ID:-unknown}"
fi

KERNEL_VAL="$(uname -r)"
ARCH_VAL="$(uname -m)"
CPU_THREADS="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)"
CPU_SOCKETS="$(lscpu 2>/dev/null | awk -F: '/^Socket\(s\):/{gsub(/ /,"",$2); print $2}' || echo "1")"
CPU_CORES_PER_SOCKET="$(lscpu 2>/dev/null | awk -F: '/^Core\(s\) per socket:/{gsub(/ /,"",$2); print $2}' || echo "$CPU_THREADS")"
CPU_MODEL="$(lscpu 2>/dev/null | awk -F: '/^Model name:/{sub(/^ +/,"",$2); print $2; exit}' || awk -F: '/^model name/{sub(/^ +/,"",$2); print $2; exit}' /proc/cpuinfo)"
[[ -z "${CPU_SOCKETS}" ]] && CPU_SOCKETS=1
[[ -z "${CPU_CORES_PER_SOCKET}" ]] && CPU_CORES_PER_SOCKET="$CPU_THREADS"
CPU_CORES=$(( CPU_SOCKETS * CPU_CORES_PER_SOCKET ))

MEM_TOTAL_MB="$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo)"
SWAP_TOTAL_MB="$(awk '/^SwapTotal:/{printf "%d", $2/1024}' /proc/meminfo)"
UPTIME_DAYS="$(awk '{printf "%.2f", $1/86400}' /proc/uptime)"
TIMEZONE_VAL="$(timedatectl show -p Timezone --value 2>/dev/null || date +%Z)"
LOCAL_DATETIME="$(date -Iseconds)"
PRIMARY_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo "unknown")"

JSON_PAYLOAD=$(printf '[{"hostname":"%s","primary_ip":"%s","os_name":"%s","os_version":"%s","kernel":"%s","architecture":"%s","cpu_model":"%s","cpu_sockets":%s,"cpu_cores":%s,"cpu_threads":%s,"mem_total_mb":%s,"swap_total_mb":%s,"uptime_days":%s,"timezone":"%s","local_datetime":"%s"}]' \
    "$(json_escape "$HOSTNAME_VAL")" \
    "$(json_escape "$PRIMARY_IP")" \
    "$(json_escape "$OS_NAME")" \
    "$(json_escape "$OS_VERSION")" \
    "$(json_escape "$KERNEL_VAL")" \
    "$(json_escape "$ARCH_VAL")" \
    "$(json_escape "${CPU_MODEL:-unknown}")" \
    "$CPU_SOCKETS" \
    "$CPU_CORES" \
    "$CPU_THREADS" \
    "$MEM_TOTAL_MB" \
    "$SWAP_TOTAL_MB" \
    "$UPTIME_DAYS" \
    "$(json_escape "$TIMEZONE_VAL")" \
    "$(json_escape "$LOCAL_DATETIME")")

psql -v ON_ERROR_STOP=1 \
     -h "$PG_HOST" \
     -p "$PG_PORT" \
     -U "$PG_USER" \
     -d "$PG_DB" \
     -c "CALL fdw.sp_ingest_agent_payload(${SERVER_ID}, 'psql', 'os_server_info', '${JSON_PAYLOAD}'::jsonb);"