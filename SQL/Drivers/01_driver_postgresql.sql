/* =========================================================================================
   DRIVER OFICIAL : POSTGRESQL (Convención Determinista: dbms_code = 'PSQL')
   ARCHIVO GITHUB : SQL/drivers/01_driver_postgresql.sql
   OBJETOS        : fdw.fn_driver_psql_version(TEXT)
                    fdw.sp_driver_psql_exec(JSONB)
                    fdw.sp_driver_psql_probe(JSONB)
========================================================================================= */

BEGIN; 

DO $$
DECLARE
    v_ext_name TEXT := 'dblink'; -- Cambiar por: 'dblink' | 'tds_fdw' | 'mysql_fdw' | 'oracle_fdw'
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
   NOMBRE      : fdw.fn_driver_psql_version
   ¿QUÉ HACE?  : Convierte una versión de texto de PostgreSQL (ej. '16.4' o '9.6.24') en un
                 número entero grande (BIGINT) comparable para validar compatibilidad de
                 consultas por rango de versiones.
   ¿QUÉ RETORNA?:
                 Retorna un valor escalar de tipo BIGINT con la versión normalizada.
   FUNCIONAMIENTO:
                 Valida que la cadena contenga solo dígitos y puntos, detecta si corresponde
                 al esquema moderno de 2 segmentos (PostgreSQL >= 10) o clásico de 3 segmentos
                 (PostgreSQL <= 9.6) y rellena cada segmento con ceros a la izquierda.
   PARÁMETROS  :
   - p_version (TEXT | Default: '0'):
       Cadena numérica de versión reportada por server_version (ej. '16.4', '14.11', '9.6.24').
       Solo admite dígitos y puntos decimales.
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_driver_psql_version(p_version TEXT DEFAULT '0')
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

    -- 2. Normalizar a BIGINT según esquema moderno (1 punto: X.Y) o clásico (2 puntos: X.Y.Z)
    IF (length(regexp_replace(v_version, '[^\.]', '', 'g'))) = 1 THEN
        SELECT coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
               || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 4, '0'::text)
        INTO v_version_int;
    ELSE
        SELECT (
            coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 2, '0'::text)
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 3), ''), '0'), 2, '0'::text)
        )
        INTO v_version_int;
    END IF;

    -- 3. Retornar entero normalizado comparable
    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_driver_psql_version(TEXT) FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_driver_psql_version(TEXT) IS
'¿QUÉ HACE?: Convierte una versión en texto de PostgreSQL (ej. 16.4 o 9.6.24) en un número entero (BIGINT) comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT con la versión normalizada.
FUNCIONAMIENTO: Valida formato numérico y rellena cada segmento separado por puntos con ceros a la izquierda según versión mayor (<10 o >=10).
PARÁMETROS:
- p_version (TEXT, default 0): Texto de la versión nativa reportada por server_version.';



/* =========================================================================================
   NOMBRE      : fdw.sp_driver_psql_exec
   ¿QUÉ HACE?  : Driver de ejecución remota para instancias PostgreSQL mediante dblink,
                 soportando extracción directa en un solo paso o extracción paginada por
                 cursor (dblink_fetch) con confirmación independiente por lote.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta los registros extraídos en
                 la tabla destino local (ip_server VARCHAR(255) para soportar IP y DNS) y
                 registra cada lote/ejecución en fdw.log_exec_query.
   FUNCIONAMIENTO:
                 Desempaqueta el contexto JSONB recibido desde fdw.sp_execute_remote_query,
                 construye cadenas libpq escapadas (real y enmascarada para auditoría),
                 inyecta timeouts remotos de sesión y ejecuta vía cursor dblink_fetch con
                 COMMIT por lote o vía dblink directo (Single-Shot), liberando siempre la
                 conexión e insertando ip_server como VARCHAR(255).
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con el contexto operativo validado (id_server, ip_text, port,
       server_version_raw, auth_user, plain_password, db_name, id_query, target_schema,
       ingest_table, insert_cols, typed_cols_def, clean_query, fetch_batch_size,
       eff_delay_ms, batch_group_id, app_name, conn_timeout, stmt_timeout, lock_timeout,
       client_encoding, sslmode, task_id, verbose).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_psql_exec(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id_server          INT     := (p_ctx ->> 'id_server')::INT;
    v_ip_text            TEXT    := p_ctx ->> 'ip_text';
    v_port               INT     := (p_ctx ->> 'port')::INT;
    v_server_version_raw TEXT    := p_ctx ->> 'server_version_raw';
    v_auth_user          TEXT    := p_ctx ->> 'auth_user';
    v_plain_password     TEXT    := p_ctx ->> 'plain_password';
    v_db_name            TEXT    := p_ctx ->> 'db_name';
    v_id_query           INT     := (p_ctx ->> 'id_query')::INT;
    v_target_schema      TEXT    := p_ctx ->> 'target_schema';
    v_ingest_table       TEXT    := p_ctx ->> 'ingest_table';
    v_insert_cols        TEXT    := p_ctx ->> 'insert_cols';
    v_typed_cols_def     TEXT    := p_ctx ->> 'typed_cols_def';
    v_clean_query        TEXT    := p_ctx ->> 'clean_query';
    v_fetch_batch_size   INT     := (p_ctx ->> 'fetch_batch_size')::INT;
    v_eff_delay_ms       INT     := (p_ctx ->> 'eff_delay_ms')::INT;
    v_batch_group_id     BIGINT  := (p_ctx ->> 'batch_group_id')::BIGINT;
    v_app_name           TEXT    := p_ctx ->> 'app_name';
    v_conn_timeout       INT     := (p_ctx ->> 'conn_timeout')::INT;
    v_stmt_timeout       INT     := (p_ctx ->> 'stmt_timeout')::INT;
    v_lock_timeout       INT     := (p_ctx ->> 'lock_timeout')::INT;
    v_client_encoding    TEXT    := p_ctx ->> 'client_encoding';
    v_sslmode            TEXT    := p_ctx ->> 'sslmode';
    v_task_id            BIGINT  := NULLIF(p_ctx ->> 'task_id', '')::BIGINT;
    v_verbose            BOOLEAN := COALESCE((p_ctx ->> 'verbose')::BOOLEAN, FALSE);

    v_srv_major_num      NUMERIC(6,2);
    v_fetch_seq          INT := 0;
    v_rows_batch         BIGINT := 0;
    v_total_rows_term    BIGINT := 0;
    v_is_last            BOOLEAN := FALSE;
    v_batch_start        TIMESTAMPTZ;
    v_err_msg            TEXT;

    v_conninfo           TEXT;
    v_conninfo_masked    TEXT;
    v_remote_header      TEXT;
    v_conn_name          TEXT;
    v_cursor_name        TEXT;
    v_debug_sql          TEXT;
    v_exec_sql           TEXT;
BEGIN
    -- 1. Aislar entorno de ejecución y silenciar logs de sentencias con credenciales en RAM
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    -- 2. Construir cadenas de conexión libpq (real y enmascarada) y cabecera de timeouts remotos
    v_srv_major_num := COALESCE(substring(v_server_version_raw FROM '^([0-9]+(?:\.[0-9]+)?)'), '10.00')::NUMERIC(6,2);

    v_conninfo := format(
        'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
        fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(v_db_name), v_port,
        fdw.fn_escape_conninfo_val(v_ip_text), fdw.fn_escape_conninfo_val(v_auth_user),
        fdw.fn_escape_conninfo_val(v_plain_password), fdw.fn_escape_conninfo_val(v_sslmode), v_conn_timeout
    );

    v_conninfo_masked := format(
        'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
        fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(v_db_name), v_port,
        fdw.fn_escape_conninfo_val(v_ip_text), fdw.fn_escape_conninfo_val(v_auth_user),
        fdw.fn_escape_conninfo_val('*********'), fdw.fn_escape_conninfo_val(v_sslmode), v_conn_timeout
    );

    v_remote_header := format('SET statement_timeout = %s; SET client_encoding = %L;', v_stmt_timeout, v_client_encoding);
    IF v_srv_major_num >= 10.00 THEN
        v_remote_header := v_remote_header || format(' SET lock_timeout = %s;', v_lock_timeout);
    END IF;

    -- 3. Bifurcar estrategia de extracción: Cursor paginado (fetch_batch_size > 0) vs Directa (Single-Shot)
    IF v_fetch_batch_size > 0 THEN
        v_conn_name   := format('conn_s%s_q%s_p%s', v_id_server, v_id_query, pg_backend_pid());
        v_cursor_name := format('cur_s%s_q%s_p%s',  v_id_server, v_id_query, pg_backend_pid());

        v_debug_sql := format($sql$
-- [PG CURSOR DEBUG | Batch=%s | Delay=%sms]
SELECT fdw.dblink_connect(%L, %L);
SELECT fdw.dblink_exec(%L, %L);
SELECT fdw.dblink_open(%L, %L, %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, t.*
FROM fdw.dblink_fetch(%L, %L, %s) AS t (
%s
);
        $sql$,
            v_fetch_batch_size, v_eff_delay_ms,
            v_conn_name, v_conninfo_masked,
            v_conn_name, v_remote_header,
            v_conn_name, v_cursor_name, v_clean_query,
            v_target_schema, v_ingest_table, v_insert_cols,
            v_ip_text, v_port,
            v_conn_name, v_cursor_name, v_fetch_batch_size,
            v_typed_cols_def
        );

        IF v_verbose THEN
            RAISE NOTICE '[PG-CURSOR] Abriendo conexión "%" y cursor "%" (group_id=%)...', v_conn_name, v_cursor_name, v_batch_group_id;
        END IF;

        -- 3.1 Abrir conexión nombrada dblink y declarar cursor remoto
        BEGIN
            IF v_conn_name = ANY(COALESCE(fdw.dblink_get_connections(), ARRAY[]::TEXT[])) THEN
                PERFORM fdw.dblink_disconnect(v_conn_name);
            END IF;
            PERFORM fdw.dblink_connect(v_conn_name, v_conninfo);
            PERFORM fdw.dblink_exec(v_conn_name, v_remote_header);
            PERFORM fdw.dblink_open(v_conn_name, v_cursor_name, v_clean_query);
        EXCEPTION WHEN OTHERS THEN
            v_err_msg := SQLERRM;
            IF v_verbose THEN
                RAISE WARNING '[PG-CURSOR] Error al conectar/abrir cursor: %', v_err_msg;
            END IF;
            IF v_conn_name = ANY(COALESCE(fdw.dblink_get_connections(), ARRAY[]::TEXT[])) THEN
                BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
            END IF;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (v_task_id, v_batch_group_id, 1, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
        END;

        -- 3.2 Iterar extracción por bloques con COMMIT por lote y control de pausa anti-saturación
        LOOP
            v_fetch_seq   := v_fetch_seq + 1;
            v_batch_start := clock_timestamp();
            v_rows_batch  := 0;

            v_exec_sql := format($sql$
                INSERT INTO %I.%I (ip_server, port, %s)
                SELECT %L::VARCHAR(255), %s::INT, t.*
                FROM fdw.dblink_fetch(%L, %L, %s) AS t (
%s
                );
            $sql$,
                v_target_schema, v_ingest_table, v_insert_cols,
                v_ip_text, v_port,
                v_conn_name, v_cursor_name, v_fetch_batch_size,
                v_typed_cols_def
            );

            BEGIN
                EXECUTE v_exec_sql;
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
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
                        RAISE WARNING '[PG-CURSOR] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                    BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                    INSERT INTO fdw.log_exec_query (
                        task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                        status, rows_affected, error_msg, query_exec, start_time
                    ) VALUES (
                        v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_db_name,
                        'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start
                    );
                    COMMIT;
                    RETURN;
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF v_verbose THEN
                        RAISE WARNING '[PG-CURSOR] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                    BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                    INSERT INTO fdw.log_exec_query (
                        task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                        status, rows_affected, error_msg, query_exec, start_time
                    ) VALUES (
                        v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_db_name,
                        'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start
                    );
                    COMMIT;
                    RETURN;
            END;

            COMMIT;

            IF v_verbose THEN
                RAISE NOTICE '[PG-CURSOR] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                    v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
            END IF;

            EXIT WHEN v_is_last;

            IF v_eff_delay_ms > 0 THEN
                IF v_verbose THEN
                    RAISE NOTICE '[PG-CURSOR] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                END IF;
                PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
            END IF;
        END LOOP;

        -- 3.3 Cerrar cursor y liberar conexión dblink nombrada
        BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;

        IF v_verbose THEN
            RAISE NOTICE '[PG-CURSOR] Finalizado con éxito -> Total lotes=% | Total filas=%', v_fetch_seq, v_total_rows_term;
        END IF;
        RETURN;

    ELSE
        -- 4. Ejecución directa en un solo paso (Single-Shot)
        v_batch_start := clock_timestamp();
        v_debug_sql   := format($sql$
INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, t.*
FROM fdw.dblink(%L, %L) AS t (
%s
);
        $sql$,
            v_target_schema, v_ingest_table, v_insert_cols,
            v_ip_text, v_port,
            v_conninfo_masked, v_remote_header || E'\n' || v_clean_query,
            v_typed_cols_def
        );

        v_exec_sql := format($sql$
            INSERT INTO %I.%I (ip_server, port, %s)
            SELECT %L::VARCHAR(255), %s::INT, t.*
            FROM fdw.dblink(%L, %L) AS t (
%s
            );
        $sql$,
            v_target_schema, v_ingest_table, v_insert_cols,
            v_ip_text, v_port,
            v_conninfo, v_remote_header || E'\n' || v_clean_query,
            v_typed_cols_def
        );

        IF v_verbose THEN
            RAISE NOTICE '[PG-DIRECT] Ejecutando extracción directa (Single-Shot)...';
        END IF;

        BEGIN
            EXECUTE v_exec_sql;
            GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

            INSERT INTO fdw.log_exec_query (
                task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                status, rows_affected, error_msg, query_exec, start_time
            ) VALUES (
                v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name,
                'OK', v_rows_batch, NULL, NULL, v_batch_start
            );

            IF v_verbose THEN
                RAISE NOTICE '[PG-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
            END IF;
        EXCEPTION
            WHEN QUERY_CANCELED THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[PG-DIRECT] Cancelado: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            WHEN OTHERS THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[PG-DIRECT] Error: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
        END;

        COMMIT;
        RETURN;
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_psql_exec(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_psql_exec(JSONB) IS
'¿QUÉ HACE?: Driver de ejecución remota para PostgreSQL mediante dblink en modo directo o paginado por cursor con COMMIT por lote.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Inserta los datos (con ip_server VARCHAR(255) para IP/DNS) en la tabla destino y audita en fdw.log_exec_query.
FUNCIONAMIENTO: Construye conninfo libpq escapado, inyecta timeouts remotos y extrae vía cursor dblink_fetch o dblink directo, enmascarando contraseñas en fallos.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto operativo empaquetado por fdw.sp_execute_remote_query.';



/* =========================================================================================
   NOMBRE      : fdw.sp_driver_psql_probe
   ¿QUÉ HACE?  : Sonda ligera de conectividad (SELECT 1) para verificar que una base de datos
                 remota de PostgreSQL esté en línea y acepte conexiones.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Finaliza sin error si la BD responde o
                 propaga la excepción de conexión/timeout hacia fdw.sp_worker_db_probe.
   FUNCIONAMIENTO:
                 Construye la cadena de conexión libpq escapada desde p_ctx con connect_timeout
                 y statement_timeout estrictos y ejecuta SELECT 1 vía fdw.dblink.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con los parámetros de conexión (ip_text, port, db_name, timeout,
       auth_user, plain_password, app_name, sslmode).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_psql_probe(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_conninfo TEXT;
BEGIN
    -- 1. Aislar search_path en contexto privilegiado
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    -- 2. Construir cadena de conexión libpq con parámetros escapados y timeout estricto
    v_conninfo := format(
        'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
        fdw.fn_escape_conninfo_val(p_ctx ->> 'app_name'),
        fdw.fn_escape_conninfo_val(p_ctx ->> 'db_name'),
        (p_ctx ->> 'port')::INT,
        fdw.fn_escape_conninfo_val(p_ctx ->> 'ip_text'),
        fdw.fn_escape_conninfo_val(p_ctx ->> 'auth_user'),
        fdw.fn_escape_conninfo_val(p_ctx ->> 'plain_password'),
        fdw.fn_escape_conninfo_val(p_ctx ->> 'sslmode'),
        (p_ctx ->> 'timeout')::INT
    );

    -- 3. Ejecutar sonda rápida SELECT 1 con límite de statement_timeout en milisegundos
    PERFORM 1 FROM fdw.dblink(v_conninfo, format('SET statement_timeout = %s; SELECT 1;', (p_ctx ->> 'timeout')::INT * 1000)) AS t(ok INT);
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_psql_probe(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_psql_probe(JSONB) IS
'¿QUÉ HACE?: Sonda ligera de conectividad (SELECT 1) para bases de datos PostgreSQL mediante dblink.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Lanza excepción si la conexión o el timeout fallan.
FUNCIONAMIENTO: Construye conninfo libpq escapado y ejecuta SELECT 1 con connect_timeout y statement_timeout estrictos.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto de conexión empaquetado por fdw.sp_worker_db_probe.';

UPDATE fdw.cat_dbms
SET is_supported = TRUE
WHERE lower(dbms_code) = 'psql' 
  AND is_driver_installed = FALSE;

-- Recompilar despachadores estáticos del núcleo para registrar los drivers
SELECT fdw.fn_rebuild_driver_dispatchers();

COMMIT;
