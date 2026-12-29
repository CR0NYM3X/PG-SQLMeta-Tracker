/* =========================================================================================
   NOMBRE      : fdw.sp_ingest_agent_payload
   ¿QUÉ HACE?  : Gateway único y agnóstico (Zero-Trust / SECURITY DEFINER) para ingesta PUSH
                 Append-Only de métricas desde agentes externos hacia CUALQUIER tabla registrada
                 en fdw.cat_target_tables (psql, mssql, mysql, oracle, etc.).
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta únicamente en la tabla histórica
                 (<esquema>.his_<tabla> o <esquema>.<tabla>) sin tocar la tabla vigente y audita
                 cada envío en fdw.log_exec_query.
   FUNCIONAMIENTO:
                 1. Valida servidor activo en fdw.cat_servers y aplica anti-spoofing comparando
                    host(inet_client_addr()) contra v_srv.ip_server (compatible con VARCHAR(255)).
                 2. Valida estructura JSONB (debe ser un arreglo).
                 3. Resuelve dinámicamente esquema, tabla y columnas permitidas desde
                    fdw.cat_target_tables y fdw.cat_target_columns (sin hardcodear esquemas).
                 4. Inserta en modo Append-Only usando %I.%I y jsonb_populate_recordset.
                 5. Audita éxito o error en fdw.log_exec_query con task_id = NULL.
   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor en fdw.cat_servers.
   - p_target_schema (TEXT | Obligatorio):
       Esquema destino registrado en fdw.cat_target_tables (ej. 'psql').
   - p_target_table (TEXT | Obligatorio):
       Tabla destino registrada en fdw.cat_target_tables (ej. 'sizes_disks').
   - p_payload (JSONB | Obligatorio):
       Arreglo JSON con los registros recolectados.
========================================================================================= */
BEGIN;

CREATE OR REPLACE PROCEDURE fdw.sp_ingest_agent_payload(
    IN p_id_server     INT,
    IN p_target_schema TEXT,
    IN p_target_table  TEXT,
    IN p_payload       JSONB
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    v_srv           RECORD;
    v_tbl           RECORD;
    v_client_ip     INET := inet_client_addr();
    v_start_time    TIMESTAMPTZ := clock_timestamp();
    v_ingest_table  TEXT;
    v_cols_list     TEXT;
    v_rows_inserted BIGINT := 0;
    v_err_msg       TEXT;
BEGIN
    -- 1. Validar que el servidor exista y esté activo en fdw.cat_servers
    SELECT s.id_server, s.ip_server, s.port
    INTO v_srv
    FROM fdw.cat_servers s
    WHERE s.id_server = p_id_server
      AND s.is_active = TRUE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'ZERO-TRUST [RECHAZADO]: id_server=% no existe o está inactivo.',
            p_id_server;
    END IF;

    -- 2. Anti-Spoofing (permite loopback 127.0.0.1/::1 y socket local; compara como texto contra VARCHAR(255))
    IF v_client_ip IS NOT NULL
       AND host(v_client_ip) NOT IN ('127.0.0.1', '::1')
       AND host(v_client_ip) <> v_srv.ip_server THEN
        RAISE EXCEPTION 'ZERO-TRUST [SPOOFING]: IP origen (%) != IP registrada (%) para id_server=%.',
            v_client_ip, v_srv.ip_server, p_id_server;
    END IF;

    -- 3. Validar estructura del payload JSONB
    IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'array' THEN
        RAISE EXCEPTION 'VALIDACIÓN [PAYLOAD]: p_payload debe ser un arreglo JSON válido.';
    END IF;

    -- 4. Resolver tabla destino y columnas permitidas desde el catálogo (Zero-Trust)
    SELECT t.id_target_table, t.target_schema, t.target_table, t.keep_latest_snapshot
    INTO v_tbl
    FROM fdw.cat_target_tables t
    WHERE lower(t.target_schema) = lower(trim(p_target_schema))
      AND lower(t.target_table)  = lower(trim(p_target_table))
      AND t.is_active = TRUE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'ZERO-TRUST [CATÁLOGO]: La tabla %.% no está registrada o está inactiva en fdw.cat_target_tables.',
            p_target_schema, p_target_table;
    END IF;

    SELECT string_agg(format('%I', c.column_name), ', ' ORDER BY c.column_order)
    INTO v_cols_list
    FROM fdw.cat_target_columns c
    WHERE c.id_target_table = v_tbl.id_target_table
      AND lower(c.column_name) NOT IN ('id', 'ip_server', 'port', 'date_insert');

    IF v_cols_list IS NULL THEN
        RAISE EXCEPTION 'VALIDACIÓN [METADATOS]: La tabla %.% no tiene columnas en fdw.cat_target_columns.',
            v_tbl.target_schema, v_tbl.target_table;
    END IF;

    v_ingest_table := CASE WHEN v_tbl.keep_latest_snapshot THEN 'his_' || v_tbl.target_table ELSE v_tbl.target_table END;

    -- 5. Insertar en modo Append-Only en la tabla histórica/ingesta (no toca la tabla vigente para evitar colisiones con TRUNCATE)
    EXECUTE format(
        'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
        'SELECT $1, $2, %s, $3 ' ||
        'FROM jsonb_populate_recordset(NULL::%I.%I, $4);',
        v_tbl.target_schema, v_ingest_table, v_cols_list,
        v_cols_list,
        v_tbl.target_schema, v_ingest_table
    )
    USING v_srv.ip_server, v_srv.port, v_start_time, p_payload;

    GET DIAGNOSTICS v_rows_inserted = ROW_COUNT;

    -- 6. Auditar éxito en bitácora forense unificada (task_id = NULL identifica ingesta PUSH)
    INSERT INTO fdw.log_exec_query (
        task_id, batch_group_id, fetch_seq, is_last_fetch,
        id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time
    ) VALUES (
        NULL, NULL, 0, TRUE,
        v_srv.id_server, 0, 'OS_AGENT:' || v_tbl.target_schema || '.' || v_tbl.target_table,
        'OK', v_rows_inserted, NULL, NULL, v_start_time
    );

EXCEPTION WHEN OTHERS THEN
    v_err_msg := SQLERRM;
    INSERT INTO fdw.log_exec_query (
        task_id, batch_group_id, fetch_seq, is_last_fetch,
        id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time
    ) VALUES (
        NULL, NULL, 0, TRUE,
        p_id_server, 0, 'OS_AGENT:' || COALESCE(p_target_schema, '?') || '.' || COALESCE(p_target_table, '?'),
        'ERROR', 0, v_err_msg, NULL, v_start_time
    );
    RAISE;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB) IS
'¿QUÉ HACE?: Gateway único y agnóstico (Zero-Trust / SECURITY DEFINER) para ingesta PUSH Append-Only de métricas desde agentes externos hacia CUALQUIER tabla registrada en fdw.cat_target_tables.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Inserta únicamente en la tabla histórica/ingesta (<esquema>.his_<tabla> o <esquema>.<tabla>) sin tocar la tabla vigente y audita en fdw.log_exec_query.
FUNCIONAMIENTO: Valida servidor activo en fdw.cat_servers, verifica anti-spoofing comparando host(inet_client_addr()) contra cat_servers.ip_server VARCHAR(255) (permite loopback en pruebas locales), resuelve dinámicamente tabla y columnas permitidas desde fdw.cat_target_tables/cat_target_columns, inserta en modo Append-Only con format(%I.%I) y audita el envío en fdw.log_exec_query.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_target_schema (TEXT, obligatorio): Esquema destino registrado en fdw.cat_target_tables (ej. psql, mssql, mysql).
- p_target_table (TEXT, obligatorio): Tabla destino registrada en fdw.cat_target_tables (ej. sizes_disks).
- p_payload (JSONB, obligatorio): Arreglo JSON con los registros recolectados.';

/*
GRANT USAGE ON SCHEMA fdw TO rol_agente_so;
GRANT EXECUTE ON PROCEDURE fdw.sp_ingest_agent_payload(INT, TEXT, TEXT, JSONB) TO rol_agente_so;


SELECT * FROM psql.his_os_server_info ORDER BY date_insert DESC LIMIT 5;
SELECT * FROM psql.his_os_resources   ORDER BY date_insert DESC LIMIT 5;
SELECT * FROM psql.his_sizes_disks    ORDER BY date_insert DESC LIMIT 10;

-- Crear un job para agrupar la consolidación de agentes
INSERT INTO fdw.jobs (job_type, run_date, orchestrator_pid, execution_params, status)
VALUES ('QA_TEST_PUSH', CURRENT_DATE, pg_backend_pid(), '{"test":true}'::jsonb, 'COMPLETED')
RETURNING job_id;


CALL fdw.sp_consolidate_current_snapshots(p_job_id => <JOB_ID>, p_verbose => TRUE);

-- Ahora sí verás las tablas vigentes actualizadas:
SELECT * FROM psql.os_server_info;
SELECT * FROM psql.os_resources;
SELECT * FROM psql.sizes_disks;

*/


COMMIT;
