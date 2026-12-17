# 🐬 Catálogo de Consultas — MySQL / MariaDB (`mysql_fdw`)

Colección homologada de consultas de monitoreo, inventario, seguridad, rendimiento y alta disponibilidad para **PG-SQLMeta-Tracker** operando sobre **`mysql_fdw` 1.2**.

> **Convención de ejecución:** Todos los catálogos recolectados a nivel `SERVER` crean automáticamente su tabla histórica particionada (`mysql.his_*` en `prttb`) y su tabla de fotografía vigente (`mysql.*` `LOGGED`), con excepción de `15_mysql_schemas_size.sql` que opera como vista analítica local Cero-Red.

---

## 📋 Índice Rápido de Scripts

| # | Archivo | Tabla / Vista Destino | Qué recolecta | Origen en MySQL | Versión |
| :-: | :--- | :--- | :--- | :--- | :-: |
| 01 | [`01_mysql_global_variables.sql`](./01_mysql_global_variables.sql) | `mysql.global_variables` | Inventario diario de parámetros de configuración global del motor. | `information_schema` / `performance_schema.global_variables` | 5.5+ |
| 02 | [`02_mysql_tables_info.sql`](./02_mysql_tables_info.sql) | `mysql.tables_info` | Tablas de usuario, motor (`InnoDB`), filas estimadas, peso en bytes (datos/índices/`data_free`) y `auto_increment`. | `information_schema.tables` | 5.5+ |
| 03 | [`03_mysql_routines_info.sql`](./03_mysql_routines_info.sql) | `mysql.routines_info` | Funciones y procedimientos almacenados, tipo de seguridad (`DEFINER`/`INVOKER`), `definer` y código fuente. | `information_schema.routines` | 5.5+ |
| 04 | [`04_mysql_indexes_info.sql`](./04_mysql_indexes_info.sql) | `mysql.indexes_info` | Índices, columnas, orden, unicidad, tipo (`BTREE`/`FULLTEXT`), cardinalidad y visibilidad (`is_visible`). | `information_schema.statistics` | 5.5+ |
| 05 | [`05_mysql_triggers_info.sql`](./05_mysql_triggers_info.sql) | `mysql.triggers_info` | Disparadores (triggers), tabla afectada, evento (`INSERT`/`UPDATE`/`DELETE`), `definer` y definición SQL. | `information_schema.triggers` | 5.5+ |
| 06 | [`06_mysql_events_info.sql`](./06_mysql_events_info.sql) | `mysql.events_info` | Eventos programados nativos (Event Scheduler), frecuencia, estado (`ENABLED`/`DISABLED`), última ejecución y código. | `information_schema.events` | 5.5+ |
| 07 | [`07_mysql_foreign_keys.sql`](./07_mysql_foreign_keys.sql) | `mysql.foreign_keys` | Mapa de llaves foráneas e integridad referencial (tabla/columna origen y referenciada). | `information_schema.key_column_usage` | 5.5+ |
| 08 | [`08_mysql_user_privileges.sql`](./08_mysql_user_privileges.sql) | `mysql.user_privileges` | Auditoría de privilegios globales por cuenta (`SUPER`, `GRANT OPTION`, `FILE`, `PROCESS`, etc.). | `information_schema.user_privileges` | 5.5+ |
| 09 | [`09_mysql_schema_privileges.sql`](./09_mysql_schema_privileges.sql) | `mysql.schema_privileges` | Auditoría granular de privilegios asignados por base de datos / esquema. | `information_schema.schema_privileges` | 5.5+ |
| 10 | [`10_mysql_roles_edges.sql`](./10_mysql_roles_edges.sql) | `mysql.roles_edges` | Asignación de roles a usuarios y bandera `WITH_ADMIN_OPTION`. | `mysql.role_edges` | 8.0+ |
| 11 | [`11_mysql_global_status.sql`](./11_mysql_global_status.sql) | `mysql.global_status` | Contadores y métricas de estado en vivo (conexiones, `Slow_queries`, `Aborted_connects`, Buffer Pool). | `information_schema` / `performance_schema.global_status` | 5.5+ |
| 12 | [`12_mysql_processlist.sql`](./12_mysql_processlist.sql) | `mysql.processlist` | Sesiones y consultas activas en tiempo real (usuario, host, BD, tiempo, estado y SQL en curso). | `information_schema.processlist` | 5.5+ |
| 13 | [`13_mysql_unused_indexes.sql`](./13_mysql_unused_indexes.sql) | `mysql.unused_indexes` | Índices que nunca han sido usados por el optimizador desde el último reinicio. | `sys.schema_unused_indexes` | 5.7+ |
| 14 | [`14_mysql_table_io_waits.sql`](./14_mysql_table_io_waits.sql) | `mysql.table_io_waits` | Estadísticas acumuladas de actividad I/O (`read`, `insert`, `update`, `delete`) y latencia de espera por tabla. | `performance_schema.table_io_waits_summary_by_table` | 5.6+ |
| 15 | [`15_mysql_schemas_size.sql`](./15_mysql_schemas_size.sql) | `mysql.vw_schemas_size` | Vista analítica local (Cero-Red) que totaliza el tamaño en MB/GB por base de datos desde `mysql.tables_info`. | Vista local en PostgreSQL | N/A |
| 16 | [`16_mysql_partitions_info.sql`](./16_mysql_partitions_info.sql) | `mysql.partitions_info` | Inventario de tablas particionadas, método (`RANGE`/`LIST`/`HASH`), expresión, filas y peso por partición. | `information_schema.partitions` | 5.5+ |
| 17 | [`17_mysql_binlog_status.sql`](./17_mysql_binlog_status.sql) | `mysql.binlog_status` | Estado atómico de Binary Logs, GTID, canales de replicación y motores de almacenamiento. | `performance_schema.log_status` | 8.0+ |
| 18 | [`18_mysql_innodb_locks.sql`](./18_mysql_innodb_locks.sql) | `mysql.innodb_locks` | Transacciones activas de InnoDB, tiempo en espera, tablas/filas bloqueadas y consulta SQL asociada. | `information_schema.innodb_trx` | 5.5+ |

---

# Ejemplo de ejecución
```sql
SET fdw.vault_key = '<TU_LLAVE_MAESTRA>';

DO $$
DECLARE
    v_qids INT[];
BEGIN
    SELECT array_agg(id_query ORDER BY id_query) INTO v_qids
    FROM fdw.cat_queries
    WHERE query_name IN (
        'mysql_partitions_info',
        'mysql_binlog_status',
        'mysql_innodb_locks'
    );

    CALL fdw.sp_orchestrate_remote_tasks(
        p_server_ids            => ARRAY[2348],
        p_query_ids             => v_qids,
        p_max_workers           => 3,
        p_require_healthy       => TRUE,
        p_consolidate_snapshots => TRUE,
        p_verbose               => TRUE
    );
END $$;

-- Verificación de resultados
SELECT * FROM mysql.vw_schemas_size;
SELECT * FROM mysql.partitions_info ORDER BY table_schema, table_name, partition_ordinal_position;
SELECT * FROM mysql.binlog_status;
SELECT * FROM mysql.innodb_locks    ORDER BY trx_started ASC;
```

---

## 🔐 Prerrequisitos Mínimos de Privilegios en MySQL

Para que el usuario de monitoreo (ej. `'user_test'@'<host>'`) ejecute el catálogo completo bajo el principio de menor privilegio:

```sql
-- Lectura de parámetros y métricas (MySQL 5.7+ / 8.0+)
GRANT SELECT ON performance_schema.global_variables TO 'user_test'@'<host>';
GRANT SELECT ON performance_schema.global_status TO 'user_test'@'<host>';
GRANT SELECT ON performance_schema.table_io_waits_summary_by_table TO 'user_test'@'<host>';
GRANT SELECT ON performance_schema.log_status TO 'user_test'@'<host>';

-- Índices no utilizados (MySQL 5.7+)
GRANT SELECT ON sys.schema_unused_indexes TO 'user_test'@'<host>';

-- Roles (MySQL 8.0+)
GRANT SELECT ON mysql.role_edges TO 'user_test'@'<host>';

-- Visibilidad global de sesiones y bloqueos InnoDB + estado de binlog
GRANT PROCESS, BACKUP_ADMIN ON *.* TO 'user_test'@'<host>';



-- Lectura para mysql_unused_indexes, mysql_table_io_waits, mysql_binlog_status y mysql_roles_edges
GRANT SELECT ON sys.schema_unused_indexes TO 'user_test'@'<host>';
GRANT SELECT ON performance_schema.table_io_waits_summary_by_table TO 'user_test'@'<host>';
GRANT SELECT ON performance_schema.log_status TO 'user_test'@'<host>';
GRANT SELECT ON mysql.role_edges TO 'user_test'@'<host>';

GRANT SELECT ON performance_schema.table_io_waits_summary_by_index_usage TO 'sysvertex'@'10.28.230.123';

-- Privilegio PROCESS (processlist global e innodb_trx) y BACKUP_ADMIN (performance_schema.log_status en MySQL 8.0+)
GRANT PROCESS, BACKUP_ADMIN ON *.* TO 'user_test'@'<host>';


