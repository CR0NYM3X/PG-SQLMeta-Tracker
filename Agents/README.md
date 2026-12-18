 
# Agente de Monitoreo PUSH Zero-Trust (`PG-SQLMeta-Tracker`)

Módulo agnóstico para recolectar métricas a nivel de Sistema Operativo (discos, memoria, CPU, etc.) desde servidores Linux donde **no se permite acceso SQL con `COPY ... FROM PROGRAM`** (entornos bancarios, PCI DSS, ISO 27001 o usuarios con privilegios mínimos).

## Arquitectura de Seguridad (Zero-Trust)
- El servidor remoto **no tiene permisos** (`SELECT`, `INSERT`, `UPDATE`, `DELETE`) sobre ninguna tabla del repositorio central.
- Su único privilegio es ejecutar el procedimiento gateway **`fdw.sp_ingest_agent_payload`** (`SECURITY DEFINER`), ubicado en `06_orchestrator.sql`.
- El gateway es **100% agnóstico**: resuelve dinámicamente el esquema, la tabla y las columnas permitidas desde `fdw.cat_target_tables` y `fdw.cat_target_columns`. Funciona para `psql`, `mssql`, `mysql`, `oracle` o cualquier tabla futura sin modificar su `search_path`.
- **Anti-Spoofing activo:** Valida que la IP real de origen (`inet_client_addr()`) coincida con la registrada en `fdw.cat_servers.ip_server` (permite `127.0.0.1`/`::1` y socket local en pruebas).
- **Auditoría unificada:** Cada envío exitoso o rechazado queda registrado en `fdw.log_exec_query` bajo `db_name = 'OS_AGENT:<esquema>.<tabla>'`.

## Estructura de Carpetas en el Servidor Remoto
```text
/Agents/
├── run_agent.sh               # Orquestador único que se programa en cron
├── agent.env                  # Variables de conexión e identidad del servidor
└── collectors/                # Colectores .sh independientes (ejecución conjunta o individual)
    └── 01_collect_disks.sh    # Colector de discos en GB -> psql.sizes_disks

```

---

## Paso 1: Ejemplo de configuración en el Servidor Central (`db_test`)

1. Asegúrate de tener desplegados:
* `06_orchestrator.sql` (incluye `fdw.sp_ingest_agent_payload` y su `COMMENT`).
* El archivo de definición de la tabla destino (ej. `21_psql_sizes_disks.sql`, que registra `psql.sizes_disks` y crea `psql.his_sizes_disks` + `psql.sizes_disks`).


2. **Crea el usuario de servicio** con el nombre que defina tu organización (no se crea automáticamente en `06_orchestrator.sql` para respetar la nomenclatura de cada cliente) y otórgale **únicamente** el permiso de ejecución sobre el gateway:
```sql
CREATE USER svc_os_agent WITH PASSWORD 'TU_PASSWORD_SEGURO';

GRANT USAGE ON SCHEMA fdw TO svc_os_agent;
GRANT EXECUTE ON PROCEDURE fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB) TO svc_os_agent;

```


> **Nota:** Si deseas manejar grupos de permisos en lugar de otorgar permisos directo al usuario, puedes crear un rol sin login (`CREATE ROLE rol_agente_so NOLOGIN;`), darle el `GRANT` a ese rol y luego asignar `GRANT rol_agente_so TO svc_os_agent;`.


3. **Configura `pg_hba.conf`** en el servidor central para permitir la conexión del agente:
```text
# Pruebas locales en el mismo servidor (loopback):
host    all             all             127.0.0.1/32            trust

# Producción recomendada (solo la BD y usuario del agente, con scram-sha-256):
host    db_test         svc_os_agent    10.28.230.0/24          scram-sha-256

```


4. **Recarga la configuración** de PostgreSQL (sin reiniciar el servicio):
```bash
psql -d db_test -c "SELECT pg_reload_conf();"

```


5. **Obtén el `id_server` y `port`** asignados al servidor Linux en `fdw.cat_servers`:
```sql
SELECT id_server, ip_server, port
FROM fdw.cat_servers
WHERE is_active = TRUE
ORDER BY id_server;

```



---

## Paso 2: Instalación del Agente BASH en el Servidor Remoto Linux

1. **Crea la estructura de directorios:**
```bash
sudo mkdir -p /Agents/collectors

```


2. **Crea el archivo de configuración `/Agents/agent.env`:**
```bash
cat << 'EOF' > /Agents/agent.env
PG_HOST="IP_SERVIDOR_CENTRAL"
PG_PORT="5432"
PG_DB="db_test"
PG_USER="svc_os_agent"
SERVER_ID="58"
SERVER_PORT="5432"
EOF
chmod 600 /Agents/agent.env

```


3. **Configura `~/.pgpass`** (obligatorio en producción para no exponer la contraseña en `cron` ni en variables de entorno):
```bash
echo "IP_SERVIDOR_CENTRAL:5432:db_test:svc_os_agent:TU_PASSWORD_SEGURO" >> ~/.pgpass
chmod 600 ~/.pgpass

```


> **Importante:** PostgreSQL ignora `~/.pgpass` si no tiene permisos estrictos `0600`.


4. **Crea el orquestador `/Agents/run_agent.sh`:**
```bash
cat << 'EOF' > /Agents/run_agent.sh
#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COLLECTORS_DIR="${BASE_DIR}/collectors"

if [[ -f "${BASE_DIR}/agent.env" ]]; then
    # shellcheck disable=SC1091
    source "${BASE_DIR}/agent.env"
fi

echo "[$(date '+\%F \%T')] [VANGUARD AGENT] Iniciando colectores en${COLLECTORS_DIR}"

for script in "${COLLECTORS_DIR}"/*.sh; do
    [[ -f "$script" ]] || continue
    [[ -x "$script" ]] || { echo "[SKIP] Sin permiso de ejecución: $(basename "$script")"; continue; }

    echo "[$(date '+%F %T')] [RUN] $(basename "$script")"
    if "$script"; then
        echo "[$(date '+%F %T')] [OK]  $(basename "$script")"
    else
        echo "[$(date '+%F %T')] [ERR] $(basename "$script") falló (se continúa con los demás)" >&2
    fi
done
EOF

```


5. **Crea el colector de discos `/Agents/collectors/01_collect_disks.sh`:**
```bash
cat << 'EOF' > /Agents/collectors/01_collect_disks.sh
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
SERVER_PORT="${SERVER_PORT:-5432}"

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
EOF

```


6. **Asigna permisos de ejecución a los scripts BASH:**
```bash
chmod +x /Agents/run_agent.sh
chmod +x /Agents/collectors/01_collect_disks.sh

```



---

## Paso 3: Prueba Manual y Programación en `cron`

1. **Prueba ejecutando el orquestador completo:**
```bash
/Agents/run_agent.sh

```


*(También puedes probar un colector de forma aislada: `/Agents/collectors/01_collect_disks.sh`)*
2. **Programa el orquestador en `crontab -e`** (un solo cron ejecuta todos los `.sh` dentro de `collectors/`):
```cron
# Ejecución diaria de todos los colectores a las 06:00 AM
0 6 * * * /Agents/run_agent.sh >> /var/log/vanguard_agent.log 2>&1

```


*(Opcional: Si algún colector requiere una frecuencia distinta, puedes agendarlo aparte)*:
```cron
# Ejemplo: discos cada 30 minutos
*/30 * * * * /Agents/collectors/01_collect_disks.sh >> /var/log/disks_agent.log 2>&1

```



---

## Paso 4: Validación en la Base de Datos Central (`db_test`)

```sql
-- 1. Fotografía vigente por servidor
SELECT id, ip_server, port, size, used, avail, use_percentage, disk_name, date_insert
FROM psql.sizes_disks
ORDER BY ip_server, use_percentage DESC;

-- 2. Histórica particionada (prttb.*)
SELECT id, ip_server, port, size, used, avail, use_percentage, disk_name, date_insert
FROM psql.his_sizes_disks
ORDER BY date_insert DESC
LIMIT 20;

-- 3. Auditoría forense unificada (éxitos, errores e intentos de spoofing)
SELECT id_server, db_name, status, rows_affected, error_msg, date_insert
FROM fdw.log_exec_query
WHERE db_name LIKE 'OS_AGENT%'
ORDER BY id DESC
LIMIT 10;

```
 
 
