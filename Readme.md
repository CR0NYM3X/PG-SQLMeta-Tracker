
<div align="center">

<img width="2656" height="1562" alt="LOGO1" src="https://github.com/user-attachments/assets/c4cec121-2676-4f3d-86d7-ca276d52f8c4" />

# PG-SQLMeta-Tracker
**Centralized, Agentless & High-Concurrency Metadata Inventory Engine for PostgreSQL, SQL Server & MySQL**

[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-13%2B-336791?style=for-the-badge&logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![SQL Server](https://img.shields.io/badge/SQL_Server-2012%2B-CC2927?style=for-the-badge&logo=microsoftsqlserver&logoColor=white)](https://www.microsoft.com/sql-server)
[![MySQL](https://img.shields.io/badge/MySQL-4479A1?style=for-the-badge&logo=mysql&logoColor=white)]()
[![Zero Agents](https://img.shields.io/badge/Agents_Required-ZERO-00C853?style=for-the-badge)]()
[![Security](https://img.shields.io/badge/Vault-AES--256_Zero--Trust-1E293B?style=for-the-badge)]()

*Administra, audita y gobierna miles de instancias PostgreSQL, SQL Server y MySQL desde un solo nodo central*

</div>

---

## ¿Qué es?

Un orquestador que usa conectores (`dblink` y `FDW`) para capturar **cada 24 horas** la fotografía exacta de tus bases de datos (PostgreSQL, SQL Server, MySQL y más), tú decides qué recolectar y sin revisar servidor por servidor.
Convierte los metadatos dispersos en una **memoria técnica viva**, lista para auditar, decidir y acelerar la recuperación si activas un **DRP**.

Cuando gestionas decenas, cientos o miles de instancias, pierdes visibilidad y horas valiosas armando scripts bajo demanda y consolidando cientos de archivos Excel para inventarios o reportes de parches; tiempo operativo que tu equipo debería invertir en proyectos de mayor impacto.

## 🧠 Más que un ETL: es la base de control de tu infraestructura *(CentralData)*

| | |
| :--- | :--- |
| **📦 Inventario Global**<br>BDs, usuarios, tablas, particiones, funciones, índices y estadísticas de todos tus motores en un solo lugar. | **🕵️ Auditoría de Cambios**<br>Altas, bajas y cambios en esquemas, objetos y privilegios; secuencias al límite y auditorías de SQL Server centralizadas. |
| **📊 Inteligencia y Capacidad**<br>Proyección de llenado de discos, mapa real de privilegios por usuario y métricas de evolución de tus DBMS. | **🩹 Parches y Soporte**<br>Conteo inmediato de servidores con/sin soporte y parches pendientes para priorizar ventanas de mantenimiento. |
| **🛟 Respaldo para DRP**<br>Histórico de `pg_hba.conf`, `postgresql.conf`, usuarios y sus *hashes* listos para reconstruir accesos. | **🤖 Automatización Encima**<br>No son tablas muertas: conecta tus propios flujos para **renovar, reportar o eliminar usuarios caducados**, alertar cambios o alimentar tableros. |

> **El único límite es tu imaginación:** toda tu infraestructura queda viva, vigente e histórica en PostgreSQL, lista para gobernarla como necesites.
---


 



##  ¿Cómo Funciona en 3 Pasos?

```text
  [ 1. DISCOVERY ]  ──► Verifica red (TCP), credenciales (SQL) y bases de datos activas.
         │
         ▼
  [ 2. COLLECTION ] ──► Lanza workers en paralelo según agenda (Diaria, Semanal, Mensual).
         │
         ▼
  [ 3. SNAPSHOT ]   ──► Guarda histórico particionado (prttb) y actualiza la foto vigente de hoy.
```

---

## 🚀 Despliegue Rápido

### 1. Requisitos del Nodo Central
- **PostgreSQL 13 o superior** en Linux.
- Extensiones habilitadas: `dblink`, `tds_fdw` (FreeTDS), `mysql_fdw`, `pgcrypto` y `pg_background`.
- En `postgresql.conf`, asegúrate de que `max_worker_processes` sea mayor al número de workers concurrentes que uses (el tope global por defecto en `fdw.config` es `80`).

### 2. Instalación del Motor Core
Ejecuta el instalador consolidado sobre tu base de datos central:

```bash
# Incluye empaquetados los módulos 01 al 06 (prttb, audit, pg_tcpcheck, schema_fdw, scheduled_tasks y orchestrator)
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/install_SQLMETA_Tracker.sql

# Instalación de drivers de manejadores 
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/Drivers/01_driver_postgresql.sql
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/Drivers/02_driver_sqlserver.sql
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/Drivers/03_driver_mysql.sql

```

### 3. Carga de Catálogos de Recolección
Instala al gusto las consultas colectoras para los motores que administras:

```bash
# Catálogo para SQL Server
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/queries/mssql/32_migrate_mssql_users.sql

# Catálogo para PostgreSQL
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/queries/psql/02_psql_pg_settings.sql

# Catálogo para MySQL
psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f SQL/queries/psql/01_mysql_global_variables.sql
```

---

## 🎮 Uso Diario en 3 Comandos

```sql
-- 1. Cargar la llave maestra en tu sesión privada (nunca queda guardada en historial de tablas)
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_SEGURA';

-- 2. Descubrir y certificar salud de servidores y bases de datos
CALL fdw.sp_orchestrate_discovery(
    -- p_server_ids   => '{1,2}'::INT[],
    p_max_workers  => 4,
    p_force_rescan => TRUE,
    p_verbose      => TRUE
);

-- 3. Ejecutar la recolección agendada del día y consolidar fotografías vigentes
CALL fdw.sp_orchestrate_remote_tasks(
    p_run_date              => CURRENT_DATE,
   -- p_server_ids            =>  ARRAY[57],
    --p_schedule_code  => 'WEEKLY',
    p_max_workers           => 4,
    p_require_healthy       => TRUE,
    p_consolidate_snapshots => TRUE,
    p_verbose               => TRUE
);
```

> 💡 **¿Nube PaaS o escala masiva (+6,000 servidores)?**  
> Puedes ajustar `p_run_tcp_check => FALSE` (Cloud SQL / RDS sin sonda TCP) y `p_run_db_probe => FALSE` (omite `SELECT 1` por cada BD) al ejecutar `sp_orchestrate_discovery`.

---

## 🧰 Opción Secundaria: Agentes BASH (`agents/`) — *Solo si no permiten `COPY ... FROM PROGRAM`*

> **El modo principal de PG-SQLMeta-Tracker sigue siendo 100% Agentless.**  
> Usa este módulo opcional **únicamente** en servidores Linux con políticas estrictas (ej. banca, PCI DSS, ISO 27001) donde **no está permitido** otorgar permisos de `COPY ... FROM PROGRAM` al usuario de base de datos.

**¿Cómo se protege?**
- El servidor remoto **no tiene permisos** directos sobre ninguna tabla; solo puede ejecutar **`fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB)`** (`SECURITY DEFINER`).
- Valida la IP real de origen (**Anti-Spoofing**), inserta en modo **100% *Append-Only*** (`psql.his_*`) y registra cada envío o rechazo en `fdw.log_exec_query` como `OS_AGENT:<esquema>.<tabla>`.

| Colector BASH | Qué recolecta (ciclo 24 h) | Tabla destino |
| :--- | :--- | :--- |
| `01_collect_disks.sh` | Espacio en disco en GB (`size`, `used`, `avail`, `%`) | `psql.sizes_disks` |
| `02_collect_os_info.sh` | Ficha técnica (SO, kernel, CPU/hilos, RAM total, *uptime*, *timezone*) | `psql.os_server_info` |
| `03_collect_resources_io.sh` | CPU (`usage`/`iowait`), *Load Avg*, RAM, Swap, procesos e I/O de disco* | `psql.os_resources` / `psql.os_disk_io` |

*\*Usa `iostat` (`sysstat`) si está instalado; si no, lee `/proc/diskstats` nativo del kernel automáticamente (sin paquetes extra).*

<details>
<summary><b>📖 Ver guía completa de instalación de Agentes BASH (clic para desplegar)</b></summary>

#### Estructura de carpetas del módulo
```text
agents/
├── agent.env                         # Variables de conexión e identidad (SERVER_ID)
├── run_agent.sh                      # Orquestador único que se programa en cron
├── sp_ingest_agent_payload.sql       # Gateway Zero-Trust (SECURITY DEFINER / Append-Only)
├── collectors/                       # Colectores .sh independientes
│   ├── 01_collect_disks.sh
│   ├── 02_collect_os_info.sh
│   └── 03_collect_resources_io.sh
└── Tables_queries/                   # Definición SQL individual por tabla
    ├── sizes_disks.sql
    ├── os_server_info.sql
    ├── os_resources.sql
    └── os_disk_io.sql
```

#### Paso 1: Configurar el Servidor Central (`centraldata`)
1. Despliega el gateway y las tablas destino:
   ```bash
   psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f agents/sp_ingest_agent_payload.sql
   psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f agents/Tables_queries/sizes_disks.sql
   psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f agents/Tables_queries/os_server_info.sql
   psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f agents/Tables_queries/os_resources.sql
   psql -U postgres -d centraldata -v ON_ERROR_STOP=1 -f agents/Tables_queries/os_disk_io.sql
   ```
2. Crea el usuario de servicio y dale **únicamente** acceso de ejecución al gateway (puedes usar el nombre que defina tu organización):
   ```sql
   CREATE USER svc_os_agent WITH PASSWORD 'TU_PASSWORD_SEGURO';

   GRANT USAGE ON SCHEMA fdw TO svc_os_agent;
   GRANT EXECUTE ON PROCEDURE fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB) TO svc_os_agent;
   ```
   *(Opcional: Si prefieres grupos, crea un rol `NOLOGIN`, otórgale los `GRANT` al rol y luego asígnalo al usuario).*
3. Habilita el acceso en `pg_hba.conf` y recarga PostgreSQL (sin reiniciar):
   ```text
   # Pruebas locales (loopback):
   host    all             all             127.0.0.1/32            trust

   # Producción recomendada:
   host    centraldata         svc_os_agent    10.28.230.0/24          scram-sha-256
   ```
   ```bash
   psql -d centraldata -c "SELECT pg_reload_conf();"
   ```
4. Consulta el `id_server` asignado al servidor Linux:
   ```sql
   SELECT id_server, ip_server, port
   FROM fdw.cat_servers
   WHERE is_active = TRUE
   ORDER BY id_server;
   ```

#### Paso 2: Instalar en el Servidor Remoto Linux
1. Crea las carpetas y copia `agent.env`, `run_agent.sh` y `collectors/*.sh` dentro de `/Agents/`:
   ```bash
   sudo mkdir -p /Agents/collectors
   ```
2. Configura `/Agents/agent.env` (asegúrate de que `PG_USER` coincida con tu usuario creado):
   ```bash
   cat << 'EOF' > /Agents/agent.env
   PG_HOST="IP_SERVIDOR_CENTRAL"
   PG_PORT="5432"
   PG_DB="centraldata"
   PG_USER="svc_os_agent"
   SERVER_ID="58"
   EOF
   chmod 600 /Agents/agent.env
   ```
3. Configura `~/.pgpass` (obligatorio en producción con permisos estrictos `0600` o PostgreSQL lo ignora):
   ```bash
   echo "IP_SERVIDOR_CENTRAL:5432:centraldata:svc_os_agent:TU_PASSWORD_SEGURO" >> ~/.pgpass
   chmod 600 ~/.pgpass
   ```
4. Da permisos de ejecución a los scripts:
   ```bash
   chmod +x /Agents/run_agent.sh /Agents/collectors/*.sh
   ```

#### Paso 3: Prueba Manual y Programación en `cron`
```bash
# Ejecutar todos los colectores (también puedes correr uno solo de forma aislada)
/Agents/run_agent.sh
```
Programa en `crontab -e`:
```cron
# Ejecución diaria de todos los colectores a las 06:00 AM
0 6 * * * /Agents/run_agent.sh >> /var/log/vanguard_agent.log 2>&1
```

#### Paso 4: Validar en la Base de Datos Central (`centraldata`)
```sql
-- 1. Confirmar ingesta inmediata en tablas históricas (his_*)
SELECT * FROM psql.his_sizes_disks    ORDER BY date_insert DESC LIMIT 10;
SELECT * FROM psql.his_os_server_info ORDER BY date_insert DESC LIMIT 5;
SELECT * FROM psql.his_os_resources   ORDER BY date_insert DESC LIMIT 5;
SELECT * FROM psql.his_os_disk_io     ORDER BY date_insert DESC LIMIT 10;

-- 2. Auditoría forense unificada (éxitos, errores e intentos de spoofing)
SELECT id_server, db_name, status, rows_affected, error_msg, date_insert
FROM fdw.log_exec_query
WHERE db_name LIKE 'OS_AGENT%'
ORDER BY id DESC
LIMIT 15;
```
> **Nota:** Las tablas vigentes (`psql.sizes_disks`, `psql.os_server_info`, `psql.os_resources`, `psql.os_disk_io`) se actualizan automáticamente al correr `fdw.sp_orchestrate_remote_tasks` (o manualmente invocando `fdw.sp_consolidate_current_snapshots(p_job_id => <JOB_ID>, p_verbose => TRUE)`).

</details>

---

## 🗄️ Tablas y Vistas Principales

Guía rápida para explorar catálogos, monitorear corridas en vivo y consultar bitácoras:

```sql
-- =========================================================================================
-- 1. TOPOLOGÍA, SALUD Y DESCUBRIMIENTO DE INFRAESTRUCTURA (fdw)
-- =========================================================================================
SELECT * FROM fdw.cat_servers LIMIT 10;                  -- Inventario maestro de instancias remotas (IP, puerto, motor, ambiente y credencial).
SELECT * FROM fdw.cat_server_health LIMIT 10;            -- Bitácora particionada de conectividad TCP y acceso SQL por servidor.
SELECT * FROM fdw.cat_db_health LIMIT 10;                -- Bitácora particionada de disponibilidad individual (SELECT 1) por base de datos.
SELECT * FROM fdw.cat_databases LIMIT 10;                -- Catálogo diario particionado de bases de datos activas descubiertas en cada servidor.
SELECT * FROM fdw.cat_versions LIMIT 10;                 -- Histórico diario particionado de versiones exactas del motor detectadas por servidor.

-- =========================================================================================
-- 2. SEGURIDAD, CATÁLOGO DE QUERIES Y AGENDAS (fdw)
-- =========================================================================================
SELECT * FROM fdw.cat_dbms LIMIT 10;                     -- Motores soportados por la plataforma (POSTGRESQL, SQLSERVER, etc.).
SELECT * FROM fdw.cat_logins LIMIT 10;                   -- Bóveda Zero-Trust de credenciales cifradas con AES-256 (pgcrypto).
SELECT * FROM fdw.cat_queries LIMIT 10;                  -- Diccionario de consultas recolectoras, versiones soportadas, timeouts y paginación.
SELECT * FROM fdw.cat_query_schedules LIMIT 10;          -- Reglas INCLUDE/EXCLUDE que asignan queries a ciclos, ambientes, servidores o BDs.
SELECT * FROM fdw.cat_schedules LIMIT 10;                -- Catálogo de frecuencias de ejecución (DAILY, WEEKLY, MONTHLY, ON_DEMAND, etc.).

-- =========================================================================================
-- 3. DEFINICIÓN DINÁMICA DE METADATOS DESTINO (fdw)
-- =========================================================================================
SELECT * FROM fdw.cat_target_columns LIMIT 10;           -- Definición ordenada de columnas y tipos de dato para crear tablas y recibir dblink/FDW.
SELECT * FROM fdw.cat_target_tables LIMIT 10;            -- Catálogo de tablas destino (define si particiona en prttb y si mantiene snapshot vigente).

-- =========================================================================================
-- 4. CONTROL DE ORQUESTACIÓN, WORKERS Y BITÁCORAS DE EJECUCIÓN (fdw)
-- =========================================================================================
SELECT * FROM fdw.config LIMIT 10;                       -- Parámetros globales del motor (workers máximos, timeouts, retención y modo TCP).
SELECT * FROM fdw.job_tasks LIMIT 10;                    -- Cola transaccional de cada tarea individual despachada a un worker pg_background.
SELECT * FROM fdw.jobs LIMIT 10;                         -- Cabecera maestra de cada corrida del orquestador (Discovery o Recolección).
SELECT * FROM fdw.log_exec_query LIMIT 10;               -- Bitácora particionada con filas insertadas, errores y SQL enmascarado por ejecución/lote.
SELECT * FROM fdw.log_snapshot_consolidation LIMIT 10;   -- Progreso por etapa de la consolidación atómica hacia las tablas vigentes.

-- =========================================================================================
-- 5. VISTAS OPERATIVAS DE MONITOREO EN VIVO (fdw)
-- =========================================================================================
SELECT * FROM fdw.vw_log_exec_query LIMIT 10;            -- Auditoría legible de ejecuciones con IP, nombre de query, tabla destino y duración.
SELECT * FROM fdw.vw_log_fetch_summary LIMIT 10;         -- Resumen consolidado por corrida paginada (total de lotes, filas y estatus global).
SELECT * FROM fdw.vw_query_schedules LIMIT 10;           -- Vista legible de todas las reglas de agenda activas y su alcance (servidor/BD).
SELECT * FROM fdw.vw_job_tasks LIMIT 10;                 -- Detalle en vivo de tareas por job (estatus, PID del worker, duración y error).
SELECT * FROM fdw.vw_jobs_progress LIMIT 10;             -- Tablero ejecutivo con porcentaje de avance de recolección, snapshots y tiempo restante.
SELECT * FROM fdw.vw_active_workers LIMIT 10;            -- Procesos bgworker pg_background activos en este segundo y tiempo restante de timeout.
SELECT * FROM fdw.vw_snapshot_progress LIMIT 10;         -- Avance detallado tabla por tabla durante la actualización de fotografías vigentes.

-- =========================================================================================
-- 6. MOTOR AUTÓNOMO DE PARTICIONAMIENTO (prttb)
-- =========================================================================================
SELECT * FROM prttb.ctl_partition_policy LIMIT 10;       -- Políticas de intervalo (HOURLY/DAILY/MONTHLY), retención y pre-creación por tabla.
SELECT * FROM prttb.log_partition_management LIMIT 10;   -- Bitácora de particiones creadas, purgadas por antigüedad y heartbeats de mantenimiento.

-- =========================================================================================
-- 7. AUDITORÍA DML FORENSE Y CONTROL DE EXCLUSIONES (audit)
-- =========================================================================================
SELECT * FROM audit.dml_inventory;                       -- Catálogo de tablas críticas bajo monitoreo DML y estado de sus triggers.
SELECT * FROM audit.excluded_users_dml;                  -- Lista blanca de usuarios de BD cuyas operaciones DML se excluyen de auditoría.
SELECT * FROM audit.excluded_apps_dml;                   -- Lista blanca de aplicaciones (application_name) excluidas del registro DML.
```
 


## 🧩 Ecosistema y Proyectos Base

**PG-SQLMeta-Tracker** no nació de cero; es la evolución e integración de herramientas:

### 🔧 Módulos Integrados en el Núcleo
- **[pg_prttb](https://github.com/CR0NYM3X/pg_prttb):** Motor autónomo de particionamiento dinámico y purga por retención que mantiene ligeras las tablas históricas y bitácoras.
- **[pg_tcpcheck](https://github.com/CR0NYM3X/pg_tcpcheck):** Sonda ultrarrápida de conectividad TCP a nivel de red para descartar servidores apagados o bloqueados antes de abrir sesiones SQL.
- **[pgAuditSimple](https://github.com/CR0NYM3X/pgAuditSimple):** Sistema de auditoría DML con trazabilidad completa y generación automática de scripts de *Rollback* ante cambios indebidos.

### 💡 Inspiración y Arquitectura
- **[pg-bg-orchestrator](https://github.com/CR0NYM3X/pg-bg-orchestrator):** Patrones de despacho paralelo asíncrono, válvulas de concurrencia y control de procesos huérfanos mediante `pg_background`.
- **[pg-csql-maint](https://github.com/CR0NYM3X/pg-csql-maint):** Proyecto de mantenimientos (`Analyze`, `Vacuum`, `Vacuum Full` y `Reindex`) para servidores PaaS.

 
