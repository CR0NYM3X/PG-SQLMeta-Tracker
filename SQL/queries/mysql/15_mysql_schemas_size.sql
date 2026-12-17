/* =========================================================================================
   VISTA ANALÍTICA HOMOLOGADA: mysql.vw_schemas_size (Cero-Red / ELT sobre mysql.tables_info)
   ARCHIVO GITHUB            : SQL/queries/mysql/15_mysql_schemas_size.sql
   VENTAJA ARQUITECTÓNICA    : Reutiliza la fotografía vigente mysql.tables_info sin
                               ejecutar una segunda consulta pesada sobre MySQL.
========================================================================================= */

CREATE OR REPLACE VIEW mysql.vw_schemas_size AS
SELECT
    ip_server,
    port,
    table_schema                                                                 AS schema_name,
    COUNT(*)                                                                     AS total_objects,
    SUM(CASE WHEN table_type = 'BASE TABLE' THEN 1 ELSE 0 END)                   AS total_tables,
    SUM(CASE WHEN table_type = 'VIEW'       THEN 1 ELSE 0 END)                   AS total_views,
    COALESCE(SUM(table_rows), 0)                                                 AS est_rows,
    ROUND(COALESCE(SUM(data_length), 0)  / 1024.0 / 1024.0, 2)                   AS data_mb,
    ROUND(COALESCE(SUM(index_length), 0) / 1024.0 / 1024.0, 2)                   AS index_mb,
    ROUND(COALESCE(SUM(data_free), 0)    / 1024.0 / 1024.0, 2)                   AS free_mb,
    ROUND(COALESCE(SUM(data_length + index_length), 0) / 1024.0 / 1024.0, 2)     AS total_mb,
    ROUND(COALESCE(SUM(data_length + index_length), 0) / 1024.0 / 1024.0 / 1024.0, 4) AS total_gb
FROM mysql.tables_info
GROUP BY ip_server, port, table_schema
ORDER BY ip_server, port, total_mb DESC;

COMMENT ON VIEW mysql.vw_schemas_size IS
'Resumen FinOps de tamaño total por base de datos MySQL (datos, índices, fragmentación) calculado localmente sobre mysql.tables_info.';

-- Verificación inmediata
SELECT * FROM mysql.vw_schemas_size;
