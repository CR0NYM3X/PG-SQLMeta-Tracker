/* =========================================================================================
   DRIVER OFICIAL : SQL SERVER (Convención Determinista: dbms_code = 'MSSQL')
   ARCHIVO GITHUB : SQL/drivers/02_driver_sqlserver.sql
   OBJETOS        : fdw.fn_driver_mssql_version(TEXT)
                    fdw.sp_driver_mssql_exec(JSONB)
                    fdw.sp_driver_mssql_probe(JSONB)
========================================================================================= */


BEGIN; 

DO $$
DECLARE
    v_ext_name TEXT := 'tds_fdw'; -- Cambiar por: 'dblink' | 'tds_fdw' | 'mysql_fdw' | 'oracle_fdw'
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_extension WHERE extname = v_ext_name) THEN
        BEGIN
            EXECUTE format('CREATE EXTENSION IF NOT EXISTS %I WITH SCHEMA fdw;', v_ext_name);
            RAISE NOTICE '[OK] Extensión "%" instalada automáticamente en el esquema fdw.', v_ext_name;
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'ABORTADO [PRERREQUISITO]: La extensión "%" no está instalada y no pudo crearse (%). Instalación del driver cancelada.',
                v_ext_name, SQLERRM;
        END;
    ELSE
        RAISE NOTICE '[OK] Extensión "%" verificada en pg_extension.', v_ext_name;
    END IF;
END $$;

/* =========================================================================================
   NOMBRE      : fdw.fn_driver_mssql_version
   ¿QUÉ HACE?  : Convierte una versión de texto de SQL Server (ej. '15.0.4510.2' o '16.0.1000.6')
                 en un número entero grande (BIGINT) comparable para validar compatibilidad de
                 consultas por rango de versiones.
   ¿QUÉ RETORNA?:
                 Retorna un valor escalar de tipo BIGINT con la versión normalizada de 4 segmentos.
   FUNCIONAMIENTO:
                 Valida que la cadena contenga solo dígitos y puntos, separa los 4 componentes de
                 productversion (Major.Minor.Build.Revision) y los rellena con ceros a la izquierda
                 con anchos fijos (0, 3, 6, 3).
   PARÁMETROS  :
   - p_version (TEXT | Default: '0'):
       Cadena numérica de versión reportada por SERVERPROPERTY('productversion')
       (ej. '15.0.4510.2'). Solo admite dígitos y puntos decimales.
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_driver_mssql_version(p_version TEXT DEFAULT '0')
RETURNS BIGINT
LANGUAGE plpgsql
IMMUTABLE
STRICT
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_version     VARCHAR := coalesce(NULLIF(trim(p_version), ''), '0');
    v_version_int BIGINT;
BEGIN
    -- 1. Validar formato numérico estricto de la cadena de versión
    IF v_version !~ '^[0-9.]+$' THEN
        RAISE EXCEPTION 'Valor ingresado invalido (%), solo numeros enteros o con decimales', v_version;
    END IF;

    -- 2. Normalizar los 4 segmentos de SQL Server (Major.Minor.Build.Revision) a BIGINT
    SELECT (
        coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
        || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 3, '0'::text)
        || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 3), ''), '0'), 6, '0'::text)
        || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 4), ''), '0'), 3, '0'::text)
    )
    INTO v_version_int;

    -- 3. Retornar entero normalizado comparable
    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_driver_mssql_version(TEXT) FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_driver_mssql_version(TEXT) IS
'¿QUÉ HACE?: Convierte una versión en texto de SQL Server (ej. 15.0.4510.2) en un número entero (BIGINT) comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT con la versión normalizada.
FUNCIONAMIENTO: Divide productversion en 4 segmentos (Major.Minor.Build.Revision) y rellena con ceros a la izquierda (0,3,6,3).
PARÁMETROS:
- p_version (TEXT, default 0): Texto de la versión nativa reportada por SERVERPROPERTY(productversion).';



/* =========================================================================================
   NOMBRE      : fdw.sp_driver_mssql_exec
   ¿QUÉ HACE?  : Driver de ejecución remota para instancias SQL Server mediante tds_fdw,
                 soportando extracción directa en un solo paso o paginación remota por bloques
                 (estrategia Keyset ultra-rápida o OFFSET/FETCH) con COMMIT por cada lote.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta los registros extraídos en
                 la tabla destino local (ip_server VARCHAR(255) para soportar IP y DNS) y
                 registra cada lote/ejecución en fdw.log_exec_query.
   FUNCIONAMIENTO:
                 Crea objetos efímeros identificados por hash MD5 (SERVER, USER MAPPING y FOREIGN
                 TABLE sobre tds_fdw), ejecuta la extracción directa o paginada con COMMIT por
                 lote insertando ip_server como VARCHAR(255), enmascara la contraseña en
                 v_debug_sql ante errores y limpia siempre los objetos efímeros al finalizar.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con el contexto operativo validado (id_server, ip_text, port, auth_user,
       plain_password, db_name, id_query, target_schema, ingest_table, insert_cols,
       typed_cols_def, clean_query, fetch_batch_size, eff_delay_ms, pagination_column,
       batch_group_id, user_mapping, tds_version, task_id, verbose).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_mssql_exec(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id_server         INT     := (p_ctx ->> 'id_server')::INT;
    v_ip_text           TEXT    := p_ctx ->> 'ip_text';
    v_port              INT     := (p_ctx ->> 'port')::INT;
    v_auth_user         TEXT    := p_ctx ->> 'auth_user';
    v_plain_password    TEXT    := p_ctx ->> 'plain_password';
    v_db_name           TEXT    := p_ctx ->> 'db_name';
    v_id_query          INT     := (p_ctx ->> 'id_query')::INT;
    v_target_schema     TEXT    := p_ctx ->> 'target_schema';
    v_ingest_table      TEXT    := p_ctx ->> 'ingest_table';
    v_insert_cols       TEXT    := p_ctx ->> 'insert_cols';
    v_typed_cols_def    TEXT    := p_ctx ->> 'typed_cols_def';
    v_clean_query       TEXT    := p_ctx ->> 'clean_query';
    v_fetch_batch_size  INT     := (p_ctx ->> 'fetch_batch_size')::INT;
    v_eff_delay_ms      INT     := (p_ctx ->> 'eff_delay_ms')::INT;
    v_pagination_column TEXT    := NULLIF(p_ctx ->> 'pagination_column', '');
    v_batch_group_id    BIGINT  := (p_ctx ->> 'batch_group_id')::BIGINT;
    v_user_mapping      TEXT    := p_ctx ->> 'user_mapping';
    v_tds_version       TEXT    := p_ctx ->> 'tds_version';
    v_task_id           BIGINT  := NULLIF(p_ctx ->> 'task_id', '')::BIGINT;
    v_verbose           BOOLEAN := COALESCE((p_ctx ->> 'verbose')::BOOLEAN, FALSE);

    v_fetch_seq         INT := 0;
    v_rows_batch        BIGINT := 0;
    v_total_rows_term   BIGINT := 0;
    v_is_last           BOOLEAN := FALSE;
    v_batch_start       TIMESTAMPTZ;
    v_err_msg           TEXT;

    v_srv_md5           TEXT;
    v_ftbl_md5          TEXT;
    v_page_query        TEXT;
    v_debug_sql         TEXT;
    v_offset_rows       BIGINT := 0;
    v_last_key_val      TEXT   := NULL;
    v_next_key_val      TEXT   := NULL;
    v_has_keyset        BOOLEAN := FALSE;
BEGIN
    -- 1. Aislar entorno de ejecución y silenciar logs de sentencias con credenciales en RAM
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    -- 2. Generar identificadores MD5 únicos para objetos efímeros tds_fdw y preparar SQL forense enmascarado
    v_srv_md5    := md5(format('SRV|%s|%s|%s|%s|%s|%s',  v_id_server, v_id_query, v_db_name, pg_backend_pid(), clock_timestamp(), random()));
    v_ftbl_md5   := md5(format('FTBL|%s|%s|%s|%s|%s|%s', v_id_server, v_id_query, v_db_name, pg_backend_pid(), clock_timestamp(), random()));
    v_has_keyset := (v_pagination_column IS NOT NULL);
    v_page_query := v_clean_query;

    v_debug_sql := format($sql$
-- ##### Creando el servidor  #####        
CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8');

-- ##### MAPEAR EL USUARIO ##### 
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password '*********');

-- ##### habilitar detalles los errores ##### 
ALTER SERVER  %I OPTIONS (ADD msg_handler 'notice');
-- ALTER SERVER  %I OPTIONS (DROP msg_handler);

-- ##### Creando la tabla ##### 
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (row_estimate_method 'execute', query %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;

-- ##### Borrando los registros #####
-- DROP FOREIGN TABLE "fdw".%I;
-- DROP USER MAPPING FOR postgres SERVER  %I;
-- DROP SERVER %I;
    $sql$,
        v_srv_md5, v_ip_text, v_port::TEXT, v_db_name, v_tds_version,
        v_user_mapping, v_srv_md5, v_auth_user,
        v_srv_md5, v_srv_md5,
        v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query,
        v_target_schema, v_ingest_table, v_insert_cols,
        v_ip_text, v_port, v_ftbl_md5, v_ftbl_md5, v_srv_md5, v_srv_md5
    );

    IF v_verbose THEN
        RAISE NOTICE '[MSSQL-TDS] Creando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
    END IF;

    -- 3. Crear SERVER, USER MAPPING y FOREIGN TABLE efímeros en fdw
    BEGIN
        EXECUTE format($sql$
            CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (
                servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8'
            );
        $sql$, v_srv_md5, v_ip_text, v_port::TEXT, v_db_name, v_tds_version);

        EXECUTE format($sql$
            CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);
        $sql$, v_user_mapping, v_srv_md5, v_auth_user, v_plain_password);

        EXECUTE format($sql$
            CREATE FOREIGN TABLE "fdw".%I (
%s
            ) SERVER %I OPTIONS (
                row_estimate_method 'execute',
                query %L
            );
        $sql$, v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query);
    EXCEPTION WHEN OTHERS THEN
        v_err_msg := SQLERRM;
        IF v_verbose THEN
            RAISE WARNING '[MSSQL-TDS] Error creando objetos efímeros: %', v_err_msg;
        END IF;
        BEGIN EXECUTE format('DROP FOREIGN TABLE IF EXISTS "fdw".%I', v_ftbl_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN EXECUTE format('DROP USER MAPPING IF EXISTS FOR %I SERVER %I', v_user_mapping, v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
        VALUES (v_task_id, CASE WHEN v_fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
        COMMIT;
        RETURN;
    END;

    COMMIT;

    -- 4. Ejecutar extracción paginada (Keyset o OFFSET/FETCH) vs extracción directa (Single-Shot)
    IF v_fetch_batch_size > 0 THEN
        IF v_verbose THEN
            RAISE NOTICE '[MSSQL-PAGED] Iniciando paginación remota -> Estrategia=% | group_id=%',
                CASE WHEN v_has_keyset THEN 'KEYSET (' || v_pagination_column || ')' ELSE 'OFFSET/FETCH' END,
                v_batch_group_id;
        END IF;

        LOOP
            v_fetch_seq   := v_fetch_seq + 1;
            v_batch_start := clock_timestamp();
            v_rows_batch  := 0;

            IF v_has_keyset THEN
                IF v_last_key_val IS NULL THEN
                    v_page_query := format(
                        E'SELECT TOP (%s) _sub.* FROM (\n%s\n) AS _sub ORDER BY _sub.%I ASC;',
                        v_fetch_batch_size, v_clean_query, v_pagination_column
                    );
                ELSE
                    v_page_query := format(
                        E'SELECT TOP (%s) _sub.* FROM (\n%s\n) AS _sub WHERE _sub.%I > %L ORDER BY _sub.%I ASC;',
                        v_fetch_batch_size, v_clean_query, v_pagination_column, v_last_key_val, v_pagination_column
                    );
                END IF;
            ELSE
                v_page_query := format(
                    E'SELECT _sub.* FROM (\n%s\n) AS _sub ORDER BY 1 OFFSET %s ROWS FETCH NEXT %s ROWS ONLY;',
                    v_clean_query, v_offset_rows, v_fetch_batch_size
                );
            END IF;

            v_debug_sql := format($sql$
CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8');
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password '*********');
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (row_estimate_method 'execute', query %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;
            $sql$,
                v_srv_md5, v_ip_text, v_port::TEXT, v_db_name, v_tds_version,
                v_user_mapping, v_srv_md5, v_auth_user,
                v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query,
                v_target_schema, v_ingest_table, v_insert_cols,
                v_ip_text, v_port, v_ftbl_md5
            );

            BEGIN
                EXECUTE format('ALTER FOREIGN TABLE "fdw".%I OPTIONS (SET query %L);', v_ftbl_md5, v_page_query);

                IF v_has_keyset THEN
                    EXECUTE format($sql$
                        WITH _batch AS (
                            INSERT INTO %I.%I (ip_server, port, %s)
                            SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I
                            RETURNING %I::TEXT AS _k
                        )
                        SELECT COUNT(*), MAX(_k) FROM _batch;
                    $sql$,
                        v_target_schema, v_ingest_table, v_insert_cols,
                        v_ip_text, v_port, v_ftbl_md5,
                        v_pagination_column
                    ) INTO v_rows_batch, v_next_key_val;

                    IF v_next_key_val IS NOT NULL THEN
                        v_last_key_val := v_next_key_val;
                    END IF;
                ELSE
                    EXECUTE format($sql$
                        INSERT INTO %I.%I (ip_server, port, %s)
                        SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;
                    $sql$,
                        v_target_schema, v_ingest_table, v_insert_cols,
                        v_ip_text, v_port, v_ftbl_md5
                    );
                    GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                    v_offset_rows := v_offset_rows + v_rows_batch;
                END IF;

                v_total_rows_term := v_total_rows_term + v_rows_batch;
                v_is_last := (v_rows_batch < v_fetch_batch_size);

                INSERT INTO fdw.log_exec_query (
                    task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                    status, rows_affected, error_msg, query_exec, start_time
                ) VALUES (
                    v_task_id, v_batch_group_id, v_fetch_seq, v_is_last, v_id_server, v_id_query, v_db_name,
                    'OK', v_rows_batch, NULL, NULL, v_batch_start
                );
            EXCEPTION
                WHEN QUERY_CANCELED THEN
                    v_err_msg := SQLERRM;
                    IF v_verbose THEN
                        RAISE WARNING '[MSSQL-PAGED] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                    COMMIT;
                    EXIT;
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF v_verbose THEN
                        RAISE WARNING '[MSSQL-PAGED] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                    COMMIT;
                    EXIT;
            END;

            COMMIT;

            IF v_verbose THEN
                RAISE NOTICE '[MSSQL-PAGED] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                    v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
            END IF;

            EXIT WHEN v_is_last;

            IF v_eff_delay_ms > 0 THEN
                IF v_verbose THEN
                    RAISE NOTICE '[MSSQL-PAGED] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                END IF;
                PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
            END IF;
        END LOOP;
    ELSE
        v_batch_start := clock_timestamp();

        IF v_verbose THEN
            RAISE NOTICE '[MSSQL-DIRECT] Ejecutando extracción directa (Single-Shot)...';
        END IF;

        BEGIN
            EXECUTE format($sql$
                INSERT INTO %I.%I (ip_server, port, %s)
                SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;
            $sql$,
                v_target_schema, v_ingest_table, v_insert_cols,
                v_ip_text, v_port, v_ftbl_md5
            );
            GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

            INSERT INTO fdw.log_exec_query (
                task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                status, rows_affected, error_msg, query_exec, start_time
            ) VALUES (
                v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name,
                'OK', v_rows_batch, NULL, NULL, v_batch_start
            );

            IF v_verbose THEN
                RAISE NOTICE '[MSSQL-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
            END IF;
        EXCEPTION
            WHEN QUERY_CANCELED THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[MSSQL-DIRECT] Cancelado: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            WHEN OTHERS THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[MSSQL-DIRECT] Error: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
        END;

        COMMIT;
    END IF;

    -- 5. Destruir objetos efímeros MD5 (Foreign Table, User Mapping y Server)
    IF v_verbose THEN
        RAISE NOTICE '[MSSQL-TDS] Limpiando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
    END IF;

    BEGIN EXECUTE format('DROP FOREIGN TABLE IF EXISTS "fdw".%I', v_ftbl_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE format('DROP USER MAPPING IF EXISTS FOR %I SERVER %I', v_user_mapping, v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
    COMMIT;
    RETURN;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_mssql_exec(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_mssql_exec(JSONB) IS
'¿QUÉ HACE?: Driver de ejecución remota para SQL Server mediante tds_fdw en modo directo o paginado (Keyset / OFFSET-FETCH) con COMMIT por lote.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Inserta los datos (con ip_server VARCHAR(255) para IP/DNS) en la tabla destino y audita en fdw.log_exec_query.
FUNCIONAMIENTO: Crea objetos efímeros MD5 en tds_fdw, extrae directo o paginado por lotes, enmascara contraseñas en errores y limpia recursos al cierre.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto operativo empaquetado por fdw.sp_execute_remote_query.';


/* =========================================================================================
   NOMBRE      : fdw.sp_driver_mssql_probe
   ¿QUÉ HACE?  : Sonda ligera de conectividad (SELECT 1) para verificar que una base de datos
                 remota de SQL Server esté en línea y acepte consultas vía tds_fdw.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Finaliza sin error si la BD responde o
                 limpia los objetos efímeros y propaga la excepción hacia fdw.sp_worker_db_probe.
   FUNCIONAMIENTO:
                 Crea un SERVER, USER MAPPING y FOREIGN TABLE efímeros identificados por MD5
                 sobre tds_fdw con la consulta SELECT 1 AS ok, ejecuta la lectura y elimina los
                 objetos atómicamente con DROP SERVER ... CASCADE.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con los parámetros de conexión (id_server, ip_text, port, db_name,
       auth_user, plain_password, tds_version, user_mapping).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_mssql_probe(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv_md5      TEXT;
    v_ftbl_md5     TEXT;
    v_user_mapping TEXT := p_ctx ->> 'user_mapping';
BEGIN
    -- 1. Aislar search_path y generar identificadores MD5 efímeros
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    v_srv_md5  := md5(format('PRB_S|%s|%s|%s|%s', (p_ctx ->> 'id_server')::INT, p_ctx ->> 'db_name', pg_backend_pid(), random()));
    v_ftbl_md5 := md5(format('PRB_T|%s|%s|%s|%s', (p_ctx ->> 'id_server')::INT, p_ctx ->> 'db_name', pg_backend_pid(), random()));

    -- 2. Crear objetos efímeros tds_fdw, ejecutar SELECT 1 y limpiar con CASCADE
    BEGIN
        EXECUTE format(
            'CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set ''UTF-8'');',
            v_srv_md5, p_ctx ->> 'ip_text', p_ctx ->> 'port', p_ctx ->> 'db_name', p_ctx ->> 'tds_version'
        );
        EXECUTE format(
            'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);',
            v_user_mapping, v_srv_md5, p_ctx ->> 'auth_user', p_ctx ->> 'plain_password'
        );
        EXECUTE format(
            'CREATE FOREIGN TABLE "fdw".%I (ok INT) SERVER %I OPTIONS (row_estimate_method ''execute'', query ''SELECT 1 AS ok'');',
            v_ftbl_md5, v_srv_md5
        );

        EXECUTE format('SELECT ok FROM "fdw".%I LIMIT 1;', v_ftbl_md5);
        EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5);
    EXCEPTION WHEN OTHERS THEN
        IF v_srv_md5 IS NOT NULL THEN
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        END IF;
        RAISE;
    END;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_mssql_probe(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_mssql_probe(JSONB) IS
'¿QUÉ HACE?: Sonda ligera de conectividad (SELECT 1) para bases de datos SQL Server mediante tds_fdw.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Lanza excepción si la conexión falla y limpia los objetos efímeros.
FUNCIONAMIENTO: Crea servidor y tabla foránea efímera MD5, ejecuta SELECT 1 y elimina los objetos con DROP SERVER CASCADE.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto de conexión empaquetado por fdw.sp_worker_db_probe.';


UPDATE fdw.cat_dbms
SET is_supported = TRUE
WHERE lower(dbms_code) = 'mssql'  
  AND is_driver_installed = FALSE;

-- Recompilar despachadores estáticos del núcleo para registrar los drivers
SELECT fdw.fn_rebuild_driver_dispatchers();


COMMIT;

