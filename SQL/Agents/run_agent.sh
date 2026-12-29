#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COLLECTORS_DIR="${BASE_DIR}/collectors"

# Cargar variables globales si existe agent.env
if [[ -f "${BASE_DIR}/agent.env" ]]; then
    # shellcheck disable=SC1091
    source "${BASE_DIR}/agent.env"
fi

echo "[$(date '+%F %T')] [VANGUARD AGENT] Iniciando ejecución de colectores en ${COLLECTORS_DIR}"

if [[ ! -d "$COLLECTORS_DIR" ]]; then
    echo "[ERROR] No existe la carpeta ${COLLECTORS_DIR}" >&2
    exit 1
fi

FOUND=0
for script in "${COLLECTORS_DIR}"/*.sh; do
    [[ -f "$script" ]] || continue
    [[ -x "$script" ]] || { echo "[SKIP] No ejecutable: $(basename "$script")"; continue; }
    FOUND=1

    echo "[$(date '+%F %T')] [RUN] $(basename "$script")"
    if "$script"; then
        echo "[$(date '+%F %T')] [OK]  $(basename "$script")"
    else
        echo "[$(date '+%F %T')] [ERR] $(basename "$script") falló (se continúa con los demás)" >&2
    fi
done

if [[ $FOUND -eq 0 ]]; then
    echo "[WARN] No se encontraron colectores ejecutables (.sh) en ${COLLECTORS_DIR}"
fi