
<img width="2656" height="1562" alt="LOGO1" src="https://github.com/user-attachments/assets/c4cec121-2676-4f3d-86d7-ca276d52f8c4" />



# PG-SQLMeta-Tracker
**Centralized, Agentless & High-Concurrency Metadata Inventory Engine for PostgreSQL & SQL Server**

[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-13%2B-336791?style=for-the-badge&logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![SQL Server](https://img.shields.io/badge/SQL_Server-2012%2B-CC2927?style=for-the-badge&logo=microsoftsqlserver&logoColor=white)](https://www.microsoft.com/sql-server)
[![Zero Agents](https://img.shields.io/badge/Agents_Required-ZERO-00C853?style=for-the-badge)]()
[![Security](https://img.shields.io/badge/Vault-AES--256_Zero--Trust-1E293B?style=for-the-badge)]()

*Administra, audita y gobierna miles de instancias PostgreSQL y SQL Server desde un solo nodo central, sin instalar agentes en tus servidores productivos.*

</div>

---

## 🎯 El Problema que Resuelve

Cuando administras decenas, cientos o **miles de instancias** de bases de datos repartidas en sucursales, centros de datos o nubes híbridas, la visibilidad se pierde:
* Nadie sabe con certeza **qué versiones** corren realmente o qué servidores tienen discos al límite.
* Instalar agentes externos en cada servidor productivo es lento, costoso y abre brechas de seguridad.
* Los scripts secuenciales tradicionales tardan **horas** y se quedan colgados cuando un servidor remoto no responde.

**PG-SQLMeta-Tracker** convierte a **PostgreSQL** en un orquestador central autónomo que descubre, valida salud, extrae metadatos en paralelo y consolida fotografías vigentes e históricas de toda tu infraestructura en cuestión de minutos.

---

## ⚡ ¿Por Qué Elegir PG-SQLMeta-Tracker?

| Característica | Impacto Real en tu Operación |
| :--- | :--- |
| **🚫 100% Agentless** | No instalas nada en los servidores remotos. Todo se ejecuta desde el nodo central vía `dblink` (PostgreSQL) y `tds_fdw` (SQL Server). |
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
* **[pg-csql-maint](https://github.com/CR0NYM3X/pg-csql-maint):** Buenas prácticas de gobernanza operativa, observabilidad en vivo y diseño orientado a producción continua.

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
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/01_pg_prttb.sql
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/02_audit_2.sql
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/03_schema_fdw.sql
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/04_scheduled_tasks.sql
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/05_orchestrator.sql

```

### 3. Carga de Catálogos de Recolección

Instala las consultas preconstruidas para los motores que administras:

```bash
# Catálogo para SQL Server
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/queries/mssql/00_install_all.sql

# Catálogo para PostgreSQL
psql -U postgres -d db_test -v ON_ERROR_STOP=1 -f SQL/queries/psql/00_install_all.sql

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

### 📊 Monitoreo en Tiempo Real

Mientras el orquestador trabaja, consulta el avance exacto desde cualquier otra sesión:

```sql
-- Avance global del job y tiempo estimado restante
SELECT * FROM fdw.vw_jobs_progress ORDER BY job_id DESC LIMIT 5;

-- Workers activos en este instante en el servidor
SELECT * FROM fdw.vw_active_workers;

``` 
