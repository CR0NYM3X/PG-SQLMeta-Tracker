#!/usr/bin/env bash
set -euo pipefail

# Cargar agent.env automáticamente si se ejecuta solo (independiente de run_agent.sh)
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


JSON_PAYLOAD="["
FIRST=1

while IFS=, read -r size used avail use_pct disk_name; do
    [[ -z "${disk_name}" ]] && continue
    [[ $FIRST -eq 0 ]] && JSON_PAYLOAD+=","
    FIRST=0

    JSON_PAYLOAD+=$(printf '{"size":%s,"used":%s,"avail":%s,"use_percentage":%s,"disk_name":"%s"}' \
        "$size" "$used" "$avail" "$use_pct" "$disk_name")
done < <(df -lBG -P | grep -v -Ei "Filesystem|S\.ficheros|tmpfs|devtmpfs|overlay|squashfs" | sed 's/G//g; s/%//g' | awk '{print $2 "," $3 "," $4 "," $5 "," $6}')

JSON_PAYLOAD+="]"

psql -v ON_ERROR_STOP=1 \
     -h "$PG_HOST" \
     -p "$PG_PORT" \
     -U "$PG_USER" \
     -d "$PG_DB" \
     -c "CALL fdw.sp_ingest_agent_payload(${SERVER_ID}, 'psql', 'sizes_disks', '${JSON_PAYLOAD}'::jsonb);"