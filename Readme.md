
<img width="2656" height="1562" alt="LOGO1" src="https://github.com/user-attachments/assets/c4cec121-2676-4f3d-86d7-ca276d52f8c4" />



# PG-SQLMeta-Tracker
**Centralized, Agentless & High-Concurrency Metadata Inventory Engine for PostgreSQL, SQL Server & MySQL**

[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-13%2B-336791?style=for-the-badge&logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![SQL Server](https://img.shields.io/badge/SQL_Server-2012%2B-CC2927?style=for-the-badge&logo=microsoftsqlserver&logoColor=white)](https://www.microsoft.com/sql-server)
[![MySQL](https://img.shields.io/badge/MySQL-4479A1?style=for-the-badge&logo=mysql&logoColor=white)]()
[![Zero Agents](https://img.shields.io/badge/Agents_Required-ZERO-00C853?style=for-the-badge)]()
[![Security](https://img.shields.io/badge/Vault-AES--256_Zero--Trust-1E293B?style=for-the-badge)]()

*Administra, audita y gobierna miles de instancias PostgreSQL, SQL Server y MySQL desde un solo nodo central, sin instalar agentes en tus servidores productivos.*

</div>

---

**¿Qué es?**
Es un **recolector centralizado de inventarios y auditorías diarias** para tus bases de datos (PostgreSQL, SQL Server, MySQL, etc.).

**¿Para qué sirve y qué problema soluciona?**
Reúne en un solo lugar la fotografía exacta de todos tus servidores (versiones, bases de datos, discos y esquemas) cada 24 horas, **eliminando el trabajo manual** de revisarlos uno por uno, dependiendo de tus necesidad tu decides que quieres guardar.

---

## 🎯 El Problema que Resuelve

Cuando administras decenas, cientos o **miles de instancias** de bases de datos repartidas en sucursales, centros de datos o nubes híbridas, la visibilidad se pierde:
* Nadie sabe con certeza **qué versiones** corren realmente o qué servidores tienen discos al límite.
* Instalar agentes externos en cada servidor productivo es lento, costoso y abre brechas de seguridad.
* Los scripts secuenciales tradicionales tardan **horas** y se quedan colgados cuando un servidor remoto no responde.

 
---

## ⚡ ¿Por Qué Elegir PG-SQLMeta-Tracker?

| Característica | Impacto Real en tu Operación |
| :--- | :--- |
| **🚫 100% Agentless** | No instalas nada en los servidores remotos. Todo se ejecuta desde el nodo central vía `dblink` (PostgreSQL) ,`tds_fdw` (SQL Server) y `mysql_fdw` (MySQL). |
| **🚀 Concurrencia Real Multi-Hilo** | Orquesta decenas de trabajadores en paralelo mediante `pg_background`, con límites de protección por servidor para nunca saturar producción. |
| **🛡️ Embudo *Fail-Fast* (Anti-Cuellos de Botella)** | Antes de lanzar consultas pesadas, filtra servidores caídos en segundos (TCP -> SQL -> DB), evitando perder tiempo en nodos inalcanzables. |
| **📸 Doble Vista: Vigente + Histórica** | Mantiene una tabla ligera con la **foto actual** de hoy para consultas instantáneas y un histórico particionado automáticamente para auditorías y tendencias. |
| **🔐 Bóveda Cero-Confianza (AES-256)** | Las credenciales viajan cifradas en reposo (`pgcrypto`), se descifran únicamente en memoria RAM durante la ejecución y jamás se imprimen en logs. |
| **📅 Agenda Inteligente y Flexible** | Define qué se recolecta cada día, semana, mes o año, con reglas de inclusión/exclusión por ambiente, servidor o patrón de base de datos. |

---

## 🧩 Ecosistema y Proyectos Base

**PG-SQLMeta-Tracker** no nació de cero; es la evolución e integración de herramientas especializadas probadas en entornos críticos de alta exigencia:

### 🔧 Módulos Integrados en el Núcleo
* **[pg_prttb](https://github.com/CR0NYM3X/pg_prttb):** Motor autónomo de particionamiento dinámico y purga por retención que mantiene ligeras las tablas históricas y bitácoras.
* **[pg_tcpcheck](https://github.com/CR0NYM3X/pg_tcpcheck):** Sonda ultrarrápida de conectividad TCP a nivel de red para descartar servidores apagados o bloqueados antes de abrir sesiones SQL.
* **[pgAuditSimple](https://github.com/CR0NYM3X/pgAuditSimple):** Sistema de auditoría DML forense con trazabilidad completa y generación automática de scripts de *Rollback* ante cambios indebidos en los catálogos.

### 💡 Inspiración y Arquitectura
* **[pg-bg-orchestrator](https://github.com/CR0NYM3X/pg-bg-orchestrator):** Patrones de despacho paralelo asíncrono, válvulas de concurrencia y control de procesos huérfanos mediante `pg_background`.
* **[pg-csql-maint](https://github.com/CR0NYM3X/pg-csql-maint):** Proyecto de mantenimientos (Analize, Vacuum, Vacuum Full y Reindex) para servidores PaaS.

---

## 🏗️ ¿Cómo Funciona en 3 Pasos?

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

* **PostgreSQL 13 o superior** en Linux.
* Extensiones habilitadas: `dblink`, `tds_fdw` (FreeTDS), `pgcrypto` y `pg_background`.

### 2. Instalación del Motor Core

Ejecuta los scripts del núcleo en orden estricto sobre tu base de datos central:

```bash
--- Aqui vienen empaquetados los archivos del 01 al 05 
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/install_SQLMETA_Tracker.sql
```

### 3. Carga de Catálogos de Recolección

Instala al gusto las consultas colectoras de datos para los motores que administras:

```bash
# Catálogo para SQL Server
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/queries/mssql/23_migrate_mssql_sp_configure_audit.sql

# Catálogo para PostgreSQL
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/queries/psql/02_psql_pg_settings.sql

```

---

## 🎮 Uso Diario en 3 Comandos

```sql
-- 1. Cargar la llave maestra en tu sesión privada (nunca queda guardada en historial de tablas)
SET fdw.vault_key = 'TU_LLAVE_MAESTRA_SEGURA';

-- 2. Descubrir y certificar salud de servidores y bases de datos
CALL fdw.sp_orchestrate_discovery(p_verbose => TRUE);

-- 3. Ejecutar la recolección agendada del día y consolidar fotografías vigentes
CALL fdw.sp_orchestrate_remote_tasks(p_verbose => TRUE);

```



### Tablas usadas 

 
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
select * from fdw.vw_log_exec_query LIMIT 10;            -- Auditoría legible de ejecuciones con IP, nombre de query, tabla destino y duración.
select * from fdw.vw_log_fetch_summary LIMIT 10;         -- Resumen consolidado por corrida paginada (total de lotes, filas y estatus global).
select * from fdw.vw_query_schedules LIMIT 10;           -- Vista legible de todas las reglas de agenda activas y su alcance (servidor/BD).
select * from fdw.vw_job_tasks  LIMIT 10;                -- Detalle en vivo de tareas por job (estatus, PID del worker, duración y error).
select * from fdw.vw_jobs_progress LIMIT 10;             -- Tablero ejecutivo con porcentaje de avance de recolección, snapshots y tiempo restante.
select * from fdw.vw_active_workers LIMIT 10;            -- Procesos bgworker pg_background activos en este segundo y tiempo restante de timeout.
select * from fdw.vw_snapshot_progress LIMIT 10;         -- Avance detallado tabla por tabla durante la actualización de fotografías vigentes.

-- =========================================================================================
-- 6. MOTOR AUTÓNOMO DE PARTICIONAMIENTO (prttb)
-- =========================================================================================
SELECT * FROM prttb.ctl_partition_policy LIMIT 10;       -- Políticas de intervalo (HOURLY/DAILY/MONTHLY), retención y pre-creación por tabla.
SELECT * FROM prttb.log_partition_management LIMIT 10;   -- Bitácora de particiones creadas, purgadas por antigüedad y heartbeats de mantenimiento.

-- =========================================================================================
-- 7. AUDITORÍA DML FORENSE Y CONTROL DE EXCLUSIONES (audit)
-- =========================================================================================
SELECT * FROM audit.dml_inventory;                       -- Catálogo de tablas críticas bajo monitoreo DML y estado de sus triggers.
select * from audit.excluded_users_dml ;                 -- Lista blanca de usuarios de BD cuyas operaciones DML se excluyen de auditoría.
select * from audit.excluded_apps_dml ;                  -- Lista blanca de aplicaciones (application_name) excluidas del registro DML.

```
