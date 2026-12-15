
# 🧪 Laboratorios Prácticos — PG-SQLMeta-Tracker

Bienvenido a la suite oficial de **11 laboratorios prácticos** de **PG-SQLMeta-Tracker**. Cada archivo `.sql` está diseñado como un módulo autocontenido, seguro y paso a paso para que puedas probar y dominar las capacidades clave del motor en entornos PostgreSQL y SQL Server.

---

## 📋 Catálogo de Laboratorios

| # | Archivo | Objetivo y Qué Vas a Aprender |
| :---: | :--- | :--- |
| **01** | [`01_lab_paginated_batch_extraction.sql`](./01_lab_paginated_batch_extraction.sql) | **Extracción Paginada por Lotes:** Extraer tablas grandes en bloques controlados (`fetch_batch_size`) con pausas anti-saturación (`fetch_delay_ms`) mediante cursores en PostgreSQL y paginación *Keyset* en SQL Server. |
| **02** | [`02_lab_process_timeout_guard.sql`](./02_lab_process_timeout_guard.sql) | **Guardián de Timeouts a Nivel de S.O.:** Cortar automáticamente procesos trabajadores (`pg_background`) colgados al exceder `process_timeout_sec` sin bloquear el resto de las tareas del job. |
| **03** | [`03_lab_schedule_precedence_and_deduplication.sql`](./03_lab_schedule_precedence_and_deduplication.sql) | **Jerarquía de Reglas y Deduplicación:** Aplicar la regla *Default-Deny* (`INCLUDE` obligatorio antes de `EXCLUDE`), resolver precedencia entre patrones y nombres exactos, y evitar ejecuciones duplicadas cuando coinciden dos ciclos (`DAILY` + `MONTHLY`). |
| **04** | [`04_lab_version_compatibility_routing.sql`](./04_lab_version_compatibility_routing.sql) | **Enrutamiento Automático por Versión:** Ejecutar distintas variantes de una misma consulta (`query_name`) según la versión exacta de cada servidor (`min_version` / `max_version`) sin duplicar reglas de agenda. |
| **05** | [`05_lab_discovery_funnel_and_massive_scale.sql`](./05_lab_discovery_funnel_and_massive_scale.sql) | **Embudo Fail-Fast de Discovery y Escala Masiva:** Filtrar rápidamente servidores apagados (`TCP_CHECK`) o con credenciales inválidas (`SQL_DISCOVERY`) y configurar el modo de escala masiva (`+6,000` servidores / Cloud) apagando `discovery_enable_db_probe`. |
| **06** | [`06_lab_atomic_snapshot_consolidation.sql`](./06_lab_atomic_snapshot_consolidation.sql) | **Consolidación Atómica de Fotografía Vigente:** Actualizar la tabla vigente (`keep_latest_snapshot = TRUE`) sin dejar ventanas en blanco y conservando intactos los datos de servidores que no corrieron ese día. |
| **07** | [`07_lab_database_level_environment_filter.sql`](./07_lab_database_level_environment_filter.sql) | **Recolección Multi-Base de Datos por Ambiente:** Ejecutar una consulta dentro de cada base de datos activa (`lvl_exec = 'DATABASE'`) filtrando por ambiente (`environment = 'PROD'`) y excluyendo bases internas del sistema. |
| **08** | [`08_lab_dynamic_query_parameters.sql`](./08_lab_dynamic_query_parameters.sql) | **Consultas Dinámicas y Contexto de Sesión:** Crear consultas auto-adaptables que leen parámetros vivos del servidor remoto y excluyen las sesiones del propio monitor (`application_name` / `APP_NAME()`). |
| **09** | [`09_lab_automated_historical_partitioning.sql`](./09_lab_automated_historical_partitioning.sql) | **Particionamiento Histórico y Retención sin Bloat:** Aprovisionar tablas históricas particionadas (`is_partitioned = TRUE` con `prttb`), validar *Partition Pruning* y purgar particiones vencidas al instante sin usar `DELETE`. |
| **10** | [`10_lab_error_diagnosis_and_targeted_rerun.sql`](./10_lab_error_diagnosis_and_targeted_rerun.sql) | **Diagnóstico Forense y Reintento Quirúrgico:** Auditar fallos en `vw_job_tasks` y `vw_log_exec_query` (con credenciales enmascaradas) y relanzar únicamente la consulta corregida (`p_query_names`) sin repetir tareas exitosas. |
| **11** | [`11_lab_incident_recovery_and_idempotent_rerun.sql`](./11_lab_incident_recovery_and_idempotent_rerun.sql) | **Recuperación ante Fallos e Idempotencia Diaria:** Manejar servidores sin alcance de red, consultas rotas y segundos intentos en el mismo día (`p_server_ids` + `p_query_names`) garantizando **cero registros duplicados**. |

---

## ⚙️ Estructura de Cada Laboratorio

Todos los archivos siguen un formato estándar dividido en **3 secciones**:
1. **Visión General y Requisitos:** Explica qué resuelve el laboratorio y qué valores marcados como `[REEMPLAZAR]` debes ajustar (llave maestra de bóveda `fdw.vault_key` e IP/puerto de tu servidor de pruebas).
2. **Sección A (Configuración):** Registra metadatos, consultas y reglas bajo el ciclo `ON_DEMAND` para no interferir con tus tareas programadas diarias.
3. **Sección B (Ejecución y Validación):** Lanza el orquestador y entrega consultas listas para verificar logs, particiones y datos consolidados.
4. **Sección C (Teardown / Limpieza):** Elimina todos los objetos, reglas, historial de prueba y tablas creadas al finalizar para dejar tu entorno 100% limpio.

> **💡 Nota Rápida sobre Discovery:** Los laboratorios configurados con `lvl_exec = 'SERVER'` funcionan de inmediato sin necesidad de ejecutar `sp_orchestrate_discovery` previamente. Únicamente los escenarios con `lvl_exec = 'DATABASE'` (como el **Laboratorio 07**) requieren tener inventario de bases de datos registrado en `fdw.cat_databases`.
