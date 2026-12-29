
# Agente de Monitoreo PUSH Zero-Trust (`PG-SQLMeta-Tracker`)

Módulo para recolectar telemetría a nivel de Sistema Operativo (espacio en disco, ficha técnica del servidor, CPU, memoria RAM, procesos e I/O de lectura/escritura) desde servidores Linux donde **no se permite acceso SQL con `COPY ... FROM PROGRAM`** (entornos bancarios, PCI DSS, ISO 27001 o usuarios con privilegios mínimos).

## Arquitectura de Seguridad (Zero-Trust)
- El servidor remoto **no tiene permisos** (`SELECT`, `INSERT`, `UPDATE`, `DELETE`) sobre ninguna tabla del repositorio central.
- Su único privilegio es ejecutar el procedimiento gateway **`fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB)`** (`SECURITY DEFINER`), ubicado en `sp_ingest_agent_payload.sql`.
- El gateway es **100% agnóstico**: resuelve dinámicamente el esquema, la tabla y las columnas permitidas desde `fdw.cat_target_tables` y `fdw.cat_target_columns`. Funciona para `psql`, `mssql`, `mysql`, `oracle` o cualquier tabla futura sin modificar su `search_path`.
- **Anti-Spoofing activo:** Valida que la IP real de origen (`inet_client_addr()`) coincida con la registrada en `fdw.cat_servers.ip_server` (permite `127.0.0.1`/`::1` y socket local en pruebas).
- **Ingesta 100% Append-Only:** El agente únicamente inserta en las tablas históricas particionadas (`psql.his_*`). Nunca ejecuta `UPDATE` ni `TRUNCATE` sobre las tablas vigentes; estas se refrescan de forma atómica con **`fdw.sp_consolidate_current_snapshots`**.
- **Auditoría unificada:** Cada envío exitoso o rechazado queda registrado en `fdw.log_exec_query` bajo `db_name = 'OS_AGENT:<esquema>.<tabla>'`.

## Estructura de Carpetas del Proyecto
```text
agents/
├── agent.env                         # Variables de conexión e identidad del servidor (SERVER_ID)
├── README.md                         # Esta guía de instalación y operación
├── run_agent.sh                      # Orquestador único que se programa en cron
├── sp_ingest_agent_payload.sql       # Gateway Zero-Trust (SECURITY DEFINER / Append-Only)
├── collectors/                       # Colectores .sh independientes (ejecución conjunta o individual)
│   ├── 01_collect_disks.sh           # Espacio en disco en GB -> psql.sizes_disks
│   ├── 02_collect_os_info.sh         # Ficha técnica (SO, kernel, CPU, RAM, TZ) -> psql.os_server_info
│   └── 03_collect_resources_io.sh    # CPU, RAM, procesos e I/O -> psql.os_resources + psql.os_disk_io
└── Tables_queries/                   # Definición SQL individual por tabla (cat_target_tables + prttb)
    ├── sizes_disks.sql               # Registra y aprovisiona psql.sizes_disks / his_sizes_disks
    ├── os_server_info.sql            # Registra y aprovisiona psql.os_server_info / his_os_server_info
    ├── os_resources.sql              # Registra y aprovisiona psql.os_resources / his_os_resources
    └── os_disk_io.sql                # Registra y aprovisiona psql.os_disk_io / his_os_disk_io

```

---

## Paso 1: Configuración en el Servidor Central (`db_test`)

1. **Despliega el gateway y las 4 tablas de telemetría:**
Ejecuta los scripts en este orden dentro de la base de datos central (`db_test`):
```bash
psql -d db_test -v ON_ERROR_STOP=1 -f sp_ingest_agent_payload.sql
psql -d db_test -v ON_ERROR_STOP=1 -f Tables_queries/sizes_disks.sql
psql -d db_test -v ON_ERROR_STOP=1 -f Tables_queries/os_server_info.sql
psql -d db_test -v ON_ERROR_STOP=1 -f Tables_queries/os_resources.sql
psql -d db_test -v ON_ERROR_STOP=1 -f Tables_queries/os_disk_io.sql

```


*(Cada script en `Tables_queries/` es idempotente, crea su tabla histórica `his_*` particionada en `prttb.*`, su índice base `(ip_server, port, date_insert DESC)` y su tabla de fotografía vigente con índice `(ip_server, port)`).*
2. **Crea el usuario de servicio** con el nombre que defina tu organización (ej. `svc_os_agent`) y otórgale **únicamente** el permiso de ejecución sobre el gateway:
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


2. **Copia los archivos del agente** al servidor remoto:
* `/Agents/agent.env`
* `/Agents/run_agent.sh`
* `/Agents/collectors/01_collect_disks.sh`
* `/Agents/collectors/02_collect_os_info.sh`
* `/Agents/collectors/03_collect_resources_io.sh`


3. **Configura `/Agents/agent.env`:**
```bash
cat << 'EOF' > /Agents/agent.env
PG_HOST="IP_SERVIDOR_CENTRAL"
PG_PORT="5432"
PG_DB="db_test"
PG_USER="svc_os_agent"
SERVER_ID="58"
EOF
chmod 600 /Agents/agent.env

```


4. **Configura `~/.pgpass`**  en el servidor SQLMETA-Tracker (obligatorio en producción para no exponer la contraseña en `cron` ni en variables de entorno):
```bash
echo "IP_SERVIDOR_CENTRAL:5432:db_test:svc_os_agent:TU_PASSWORD_SEGURO" >> ~/.pgpass
chmod 600 ~/.pgpass

```


> **Importante:** PostgreSQL ignora `~/.pgpass` si no tiene permisos estrictos `0600`.


5. **Asigna permisos de ejecución a los scripts BASH:**
```bash
chmod +x /Agents/run_agent.sh
chmod +x /Agents/collectors/*.sh

```


6. **Dependencias del Sistema Operativo (`03_collect_resources_io.sh`):**
* El colector de I/O usa `iostat` (paquete `sysstat`) como prioridad 1 si está instalado.
* Si **no** está instalado `sysstat`, utiliza automáticamente el **fallback nativo `/proc/diskstats`** (delta de 1 segundo del kernel Linux), por lo que **no requiere paquetes externos**.



---

## Paso 3: Prueba Manual y Programación en `cron`

1. **Ejecuta el orquestador completo:**
```bash
/Agents/run_agent.sh

```


*(También puedes probar cualquier colector de forma individual, ej. `/Agents/collectors/03_collect_resources_io.sh`).*
**Salida esperada:**
```text
[2026-12-21 17:15:01] [VANGUARD AGENT] Iniciando ejecución de colectores en /Agents/collectors
[2026-12-21 17:15:01] [RUN] 01_collect_disks.sh
CALL
[2026-12-21 17:15:01] [OK]  01_collect_disks.sh
[2026-12-21 17:15:01] [RUN] 02_collect_os_info.sh
CALL
[2026-12-21 17:15:01] [OK]  02_collect_os_info.sh
[2026-12-21 17:15:01] [RUN] 03_collect_resources_io.sh
CALL
CALL
[2026-12-21 17:15:02] [OK]  03_collect_resources_io.sh

```


2. **Programa el orquestador en `crontab -e`** (un solo cron ejecuta todos los `.sh` dentro de `collectors/`):
```cron
# Ejecución diaria de todos los colectores a las 06:00 AM
0 6 * * * /Agents/run_agent.sh >> /var/log/vanguard_agent.log 2>&1

```


*(Opcional: Si algún colector requiere una frecuencia distinta, puedes agendarlo aparte):*
```cron
# Ejemplo: discos cada 30 minutos
*/30 * * * * /Agents/collectors/01_collect_disks.sh >> /var/log/disks_agent.log 2>&1

```



---

## Paso 4: Validación y Consolidación en la Base de Datos Central (`db_test`)

1. **Verificar ingesta inmediata en tablas históricas (`his_*`):**
```sql
SELECT * FROM psql.his_sizes_disks    ORDER BY date_insert DESC LIMIT 10;
SELECT * FROM psql.his_os_server_info ORDER BY date_insert DESC LIMIT 5;
SELECT * FROM psql.his_os_resources   ORDER BY date_insert DESC LIMIT 5;
SELECT * FROM psql.his_os_disk_io     ORDER BY date_insert DESC LIMIT 10;

```


2. **Consolidar hacia las tablas de fotografía vigente:**
*(En operación diaria, esto lo ejecuta automáticamente `fdw.sp_orchestrate_remote_tasks`. pero si para probar manualmente los datos recién enviados por el agente debemos hacer un insert en la tabla fdw.jobs):*
```sql
INSERT INTO fdw.jobs (job_type, run_date, orchestrator_pid, execution_params, status)
VALUES ('MANUAL_PUSH_CONSOLIDATE', CURRENT_DATE, pg_backend_pid(), '{"source":"OS_AGENT"}'::jsonb, 'COMPLETED')
RETURNING job_id;

-- Sustituye <JOB_ID> por el devuelto arriba:
CALL fdw.sp_consolidate_current_snapshots(p_job_id => <JOB_ID>, p_verbose => TRUE);

```


3. **Consultar fotografías vigentes:**
```sql
SELECT * FROM psql.sizes_disks    ORDER BY ip_server, use_percentage DESC;
SELECT * FROM psql.os_server_info ORDER BY ip_server;
SELECT * FROM psql.os_resources   ORDER BY ip_server;
SELECT * FROM psql.os_disk_io     ORDER BY ip_server, disk_name;

```


4. **Auditoría forense unificada (éxitos, errores e intentos de spoofing):**
```sql
SELECT id, id_server, db_name, status, rows_affected, error_msg, date_insert
FROM fdw.log_exec_query
WHERE db_name LIKE 'OS_AGENT%'
ORDER BY id DESC
LIMIT 15;

```