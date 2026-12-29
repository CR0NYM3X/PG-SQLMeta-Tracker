/* =========================================================================================
   DRIVER PLUGIN  : ORACLE DATABASE (Convención Determinista: dbms_code = 'ORACLE')
   ARCHIVO GITHUB : SQL/drivers/04_driver_oracle.sql
   PREREQUISITO   : CREATE EXTENSION IF NOT EXISTS oracle_fdw WITH SCHEMA fdw;
   OBJETOS        : fdw.fn_driver_oracle_version(TEXT)
                    fdw.sp_driver_oracle_exec(JSONB)
                    fdw.sp_driver_oracle_probe(JSONB)
========================================================================================= */

BEGIN;


DO $$
DECLARE
    v_ext_name TEXT := 'oracle_fdw'; -- Cambiar por: 'dblink' | 'tds_fdw' | 'mysql_fdw' | 'oracle_fdw'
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
   NOMBRE      : fdw.fn_driver_oracle_version
   ¿QUÉ HACE?  : Convierte una versión en texto de Oracle Database (ej. '19.3.0.0.0', '21.3.0.0.0'
                 o '11.2.0.4.0') en un número entero grande (BIGINT) comparable para validar
                 compatibilidad de consultas por rango de versiones.
   ¿QUÉ RETORNA?:
                 Retorna un valor escalar de tipo BIGINT normalizado de 5 segmentos.
   FUNCIONAMIENTO:
                 Extrae el prefijo numérico limpio (Major.Release.Update.Patch.PortUpdate) y
                 rellena cada segmento con ceros a la izquierda con anchos fijos (0, 2, 3, 2, 2).
   PARÁMETROS  :
   - p_version (TEXT | Default: '0'):
       Cadena de versión reportada por V$VERSION o V$INSTANCE (ej. '19.0.0.0.0', '21.3.0.0.0').
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_driver_oracle_version(p_version TEXT DEFAULT '0')
RETURNS BIGINT
LANGUAGE plpgsql
IMMUTABLE
STRICT
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_clean_ver   TEXT;
    v_version_int BIGINT;
BEGIN
    -- 1. Extraer prefijo numérico limpio de la cadena de versión reportada por Oracle
    v_clean_ver := COALESCE(NULLIF(substring(trim(p_version) FROM '([0-9]+(?:\.[0-9]+)*)'), ''), '0');

    -- 2. Normalizar los 5 segmentos de versión de Oracle (Major.Release.Update.Patch.PortUpdate) a BIGINT
    SELECT (
        coalesce(NULLIF(split_part(v_clean_ver, '.', 1), ''), '0')
        || lpad(coalesce(NULLIF(split_part(v_clean_ver, '.', 2), ''), '0'), 2, '0')
        || lpad(coalesce(NULLIF(split_part(v_clean_ver, '.', 3), ''), '0'), 3, '0')
        || lpad(coalesce(NULLIF(split_part(v_clean_ver, '.', 4), ''), '0'), 2, '0')
        || lpad(coalesce(NULLIF(split_part(v_clean_ver, '.', 5), ''), '0'), 2, '0')
    )::BIGINT
    INTO v_version_int;

    -- 3. Retornar entero normalizado comparable
    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_driver_oracle_version(TEXT) FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_driver_oracle_version(TEXT) IS
'¿QUÉ HACE?: Convierte una versión en texto de Oracle Database (ej. 19.3.0.0.0 o 21.3.0.0.0) en un número entero (BIGINT) comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT normalizado.
FUNCIONAMIENTO: Extrae hasta 5 segmentos numéricos separados por puntos y los rellena con ceros a la izquierda (0,2,3,2,2).
PARÁMETROS:
- p_version (TEXT, default 0): Texto de la versión nativa reportada por V$INSTANCE.';

/* =========================================================================================
   NOMBRE      : fdw.sp_driver_oracle_exec
   ¿QUÉ HACE?  : Driver de ejecución remota para instancias Oracle Database mediante
                 oracle_fdw, soportando extracción directa en un solo paso o paginación
                 remota por bloques (ROWNUM compatible con 11g/12c/19c/21c/23ai) con COMMIT
                 por cada lote.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta los registros extraídos en
                 la tabla destino local (ip_server VARCHAR(255) para soportar IP y DNS) y
                 registra cada lote/ejecución en fdw.log_exec_query.
   FUNCIONAMIENTO:
                 Construye la cadena Easy Connect '//<host>:<port>/<service_name>' (o usa
                 custom_params->>'dbserver' si se especifica un TNS alias), crea objetos
                 efímeros identificados por hash MD5 (SERVER, USER MAPPING con opción 'user'
                 y FOREIGN TABLE con opción 'table' y readonly='true'), ejecuta directo o
                 paginado con COMMIT por lote insertando ip_server como VARCHAR(255) y limpia
                 siempre los objetos efímeros al cierre.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con el contexto operativo validado (id_server, ip_text, port,
       custom_params, auth_user, plain_password, db_name, id_query, target_schema,
       ingest_table, insert_cols, typed_cols_def, clean_query, fetch_batch_size,
       eff_delay_ms, batch_group_id, user_mapping, task_id, verbose).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_oracle_exec(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id_server         INT     := (p_ctx ->> 'id_server')::INT;
    v_ip_text           TEXT    := p_ctx ->> 'ip_text';
    v_port              INT     := (p_ctx ->> 'port')::INT;
    v_custom_params     JSONB   := COALESCE(p_ctx -> 'custom_params', '{}'::jsonb);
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
    v_batch_group_id    BIGINT  := (p_ctx ->> 'batch_group_id')::BIGINT;
    v_user_mapping      TEXT    := p_ctx ->> 'user_mapping';
    v_task_id           BIGINT  := NULLIF(p_ctx ->> 'task_id', '')::BIGINT;
    v_verbose           BOOLEAN := COALESCE((p_ctx ->> 'verbose')::BOOLEAN, FALSE);

    v_fetch_seq         INT := 0;
    v_rows_batch        BIGINT := 0;
    v_total_rows_term   BIGINT := 0;
    v_is_last           BOOLEAN := FALSE;
    v_batch_start       TIMESTAMPTZ;
    v_err_msg           TEXT;

    v_dbserver          TEXT;
    v_srv_md5           TEXT;
    v_ftbl_md5          TEXT;
    v_page_query        TEXT;
    v_debug_sql         TEXT;
    v_offset_rows       BIGINT := 0;
    v_end_row           BIGINT := 0;
BEGIN
    -- 1. Aislar entorno de ejecución y silenciar logs de sentencias con credenciales en RAM
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    -- 2. Resolver cadena dbserver (TNS alias en custom_params o Easy Connect //host:port/service) e identificadores MD5
    v_dbserver := COALESCE(
        NULLIF(trim(v_custom_params ->> 'dbserver'), ''),
        format('//%s:%s/%s', v_ip_text, v_port, v_db_name)
    );

    v_srv_md5    := md5(format('ORA_S|%s|%s|%s|%s|%s', v_id_server, v_id_query, v_db_name, pg_backend_pid(), random()));
    v_ftbl_md5   := md5(format('ORA_T|%s|%s|%s|%s|%s', v_id_server, v_id_query, v_db_name, pg_backend_pid(), random()));
    v_page_query := v_clean_query;

    v_debug_sql := format($sql$
CREATE SERVER %I FOREIGN DATA WRAPPER oracle_fdw OPTIONS (dbserver %L);
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (user %L, password '*********');
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (table %L, readonly 'true');

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;
    $sql$,
        v_srv_md5, v_dbserver,
        v_user_mapping, v_srv_md5, v_auth_user,
        v_ftbl_md5, v_typed_cols_def, v_srv_md5, '(' || v_page_query || ')',
        v_target_schema, v_ingest_table, v_insert_cols,
        v_ip_text, v_port, v_ftbl_md5
    );

    IF v_verbose THEN
        RAISE NOTICE '[ORACLE-FDW] Creando objetos efímeros MD5 -> Server="%" (dbserver=%) | ForeignTable="fdw"."%"',
            v_srv_md5, v_dbserver, v_ftbl_md5;
    END IF;

    -- 3. Crear SERVER, USER MAPPING y FOREIGN TABLE efímeros en fdw
    BEGIN
        EXECUTE format(
            'CREATE SERVER %I FOREIGN DATA WRAPPER oracle_fdw OPTIONS (dbserver %L);',
            v_srv_md5, v_dbserver
        );
        EXECUTE format(
            'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (user %L, password %L);',
            v_user_mapping, v_srv_md5, v_auth_user, v_plain_password
        );
        EXECUTE format($sql$
            CREATE FOREIGN TABLE "fdw".%I (
%s
            ) SERVER %I OPTIONS (
                table %L,
                readonly 'true'
            );
        $sql$, v_ftbl_md5, v_typed_cols_def, v_srv_md5, '(' || v_page_query || ')');
    EXCEPTION
        WHEN QUERY_CANCELED THEN
            v_err_msg := SQLERRM;
            IF v_verbose THEN
                RAISE WARNING '[ORACLE-FDW] Cancelado creando objetos efímeros: %', v_err_msg;
            END IF;
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (v_task_id, CASE WHEN v_fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, v_id_server, v_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
        WHEN OTHERS THEN
            v_err_msg := SQLERRM;
            IF v_verbose THEN
                RAISE WARNING '[ORACLE-FDW] Error creando objetos efímeros: %', v_err_msg;
            END IF;
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (v_task_id, CASE WHEN v_fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
    END;

    COMMIT;

    -- 4. Ejecutar extracción paginada (ROWNUM universal 11g+) vs extracción directa (Single-Shot)
    IF v_fetch_batch_size > 0 THEN
        IF v_verbose THEN
            RAISE NOTICE '[ORACLE-PAGED] Iniciando paginación remota (ROWNUM) -> group_id=%', v_batch_group_id;
        END IF;

        LOOP
            v_fetch_seq   := v_fetch_seq + 1;
            v_batch_start := clock_timestamp();
            v_rows_batch  := 0;
            v_end_row     := v_offset_rows + v_fetch_batch_size;

            -- Paginación compatible desde Oracle 11g hasta 23ai proyectando solo las columnas esperadas
            v_page_query := format(
                E'SELECT %s FROM (\n  SELECT _inner.*, ROWNUM AS _rn FROM (\n%s\n  ) _inner WHERE ROWNUM <= %s\n) WHERE _rn > %s',
                v_insert_cols, v_clean_query, v_end_row, v_offset_rows
            );

            v_debug_sql := format($sql$
CREATE SERVER %I FOREIGN DATA WRAPPER oracle_fdw OPTIONS (dbserver %L);
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (user %L, password '*********');
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (table %L, readonly 'true');

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;
            $sql$,
                v_srv_md5, v_dbserver,
                v_user_mapping, v_srv_md5, v_auth_user,
                v_ftbl_md5, v_typed_cols_def, v_srv_md5, '(' || v_page_query || ')',
                v_target_schema, v_ingest_table, v_insert_cols,
                v_ip_text, v_port, v_ftbl_md5
            );

            BEGIN
                EXECUTE format('ALTER FOREIGN TABLE "fdw".%I OPTIONS (SET table %L);', v_ftbl_md5, '(' || v_page_query || ')');

                EXECUTE format($sql$
                    INSERT INTO %I.%I (ip_server, port, %s)
                    SELECT %L::VARCHAR(255), %s::INT, * FROM "fdw".%I;
                $sql$,
                    v_target_schema, v_ingest_table, v_insert_cols,
                    v_ip_text, v_port, v_ftbl_md5
                );
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                v_offset_rows     := v_offset_rows + v_rows_batch;
                v_total_rows_term := v_total_rows_term + v_rows_batch;
                v_is_last         := (v_rows_batch < v_fetch_batch_size);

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
                        RAISE WARNING '[ORACLE-PAGED] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                    COMMIT;
                    EXIT;
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF v_verbose THEN
                        RAISE WARNING '[ORACLE-PAGED] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                    COMMIT;
                    EXIT;
            END;

            COMMIT;

            IF v_verbose THEN
                RAISE NOTICE '[ORACLE-PAGED] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                    v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
            END IF;

            EXIT WHEN v_is_last;

            IF v_eff_delay_ms > 0 THEN
                IF v_verbose THEN
                    RAISE NOTICE '[ORACLE-PAGED] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                END IF;
                PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
            END IF;
        END LOOP;
    ELSE
        v_batch_start := clock_timestamp();

        IF v_verbose THEN
            RAISE NOTICE '[ORACLE-DIRECT] Ejecutando extracción directa (Single-Shot)...';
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
                RAISE NOTICE '[ORACLE-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
            END IF;
        EXCEPTION
            WHEN QUERY_CANCELED THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[ORACLE-DIRECT] Cancelado: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            WHEN OTHERS THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[ORACLE-DIRECT] Error: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
        END;

        COMMIT;
    END IF;

    -- 5. Destruir objetos efímeros MD5
    IF v_verbose THEN
        RAISE NOTICE '[ORACLE-FDW] Limpiando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
    END IF;

    BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
    COMMIT;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_oracle_exec(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_oracle_exec(JSONB) IS
'¿QUÉ HACE?: Driver de ejecución remota para Oracle Database mediante oracle_fdw en modo directo o paginado por bloques ROWNUM con COMMIT por lote.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Inserta los datos (con ip_server VARCHAR(255) para IP/DNS) en la tabla destino y audita en fdw.log_exec_query.
FUNCIONAMIENTO: Crea servidor Easy Connect/TNS, user mapping y tabla foránea efímera MD5 en modo readonly, extrae directo o paginado y limpia recursos.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto operativo empaquetado por fdw.sp_execute_remote_query.';


/* =========================================================================================
   NOMBRE      : fdw.sp_driver_oracle_probe
   ¿QUÉ HACE?  : Sonda ligera de conectividad (SELECT 1 FROM DUAL) para verificar que una
                 instancia o PDB de Oracle Database esté accesible vía oracle_fdw.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Finaliza sin error si responde o limpia
                 los objetos efímeros y propaga la excepción hacia fdw.sp_worker_db_probe.
   FUNCIONAMIENTO:
                 Crea un SERVER, USER MAPPING y FOREIGN TABLE efímeros identificados por MD5
                 sobre oracle_fdw apuntando a (SELECT 1 AS ok FROM DUAL), ejecuta la lectura
                 y elimina los objetos atómicamente con DROP SERVER ... CASCADE.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con los parámetros de conexión (id_server, ip_text, port, db_name,
       custom_params, auth_user, plain_password, user_mapping).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_oracle_probe(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv_md5       TEXT;
    v_ftbl_md5      TEXT;
    v_user_mapping  TEXT  := p_ctx ->> 'user_mapping';
    v_custom_params JSONB := COALESCE(p_ctx -> 'custom_params', '{}'::jsonb);
    v_dbserver      TEXT;
BEGIN
    -- 1. Aislar search_path, resolver dbserver Easy Connect/TNS y generar identificadores MD5 efímeros
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    v_dbserver := COALESCE(
        NULLIF(trim(v_custom_params ->> 'dbserver'), ''),
        format('//%s:%s/%s', p_ctx ->> 'ip_text', p_ctx ->> 'port', p_ctx ->> 'db_name')
    );

    v_srv_md5  := md5(format('ORAP_S|%s|%s|%s|%s', (p_ctx ->> 'id_server')::INT, p_ctx ->> 'db_name', pg_backend_pid(), random()));
    v_ftbl_md5 := md5(format('ORAP_T|%s|%s|%s|%s', (p_ctx ->> 'id_server')::INT, p_ctx ->> 'db_name', pg_backend_pid(), random()));

    -- 2. Crear objetos efímeros oracle_fdw, ejecutar SELECT 1 FROM DUAL y limpiar con CASCADE
    BEGIN
        EXECUTE format(
            'CREATE SERVER %I FOREIGN DATA WRAPPER oracle_fdw OPTIONS (dbserver %L);',
            v_srv_md5, v_dbserver
        );
        EXECUTE format(
            'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (user %L, password %L);',
            v_user_mapping, v_srv_md5, p_ctx ->> 'auth_user', p_ctx ->> 'plain_password'
        );
        EXECUTE format(
            'CREATE FOREIGN TABLE "fdw".%I (ok INT) SERVER %I OPTIONS (table ''(SELECT 1 AS ok FROM DUAL)'', readonly ''true'');',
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

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_oracle_probe(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_oracle_probe(JSONB) IS
'¿QUÉ HACE?: Sonda ligera de conectividad (SELECT 1 FROM DUAL) para Oracle Database mediante oracle_fdw.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Lanza excepción si la conexión falla y limpia los objetos efímeros.
FUNCIONAMIENTO: Crea servidor Easy Connect/TNS y tabla foránea efímera MD5, ejecuta SELECT 1 FROM DUAL y elimina los objetos con CASCADE.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto de conexión empaquetado por fdw.sp_worker_db_probe.';

-- Auto-registro del motor en fdw.cat_dbms (solo habilita is_supported = TRUE si oracle_fdw está instalado)
INSERT INTO fdw.cat_dbms (
    name, dbms_code, default_port, default_db, fallback_version, is_supported
) VALUES (
    'ORACLE',
    'ORACLE',
    1521,
    'ORCL',
    '19.0',
    EXISTS (SELECT 1 FROM pg_catalog.pg_foreign_data_wrapper WHERE fdwname = 'oracle_fdw')
)
ON CONFLICT (name) DO UPDATE
SET dbms_code        = EXCLUDED.dbms_code,
    default_port     = EXCLUDED.default_port,
    default_db       = EXCLUDED.default_db,
    fallback_version = EXCLUDED.fallback_version,
    is_supported     = EXCLUDED.is_supported;

-- Consultas base de Discovery para Oracle Database (PDBs en CDB o instancia única + versión)
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec, fetch_batch_size, min_version, max_version, description
)
VALUES
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'ORACLE'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_databases'),
        'cat_databases',
        'SELECT name AS db_name, CASE WHEN open_mode LIKE ''READ WRITE%'' THEN 1 ELSE 0 END AS status FROM v$pdbs WHERE name <> ''PDB$SEED'' UNION ALL SELECT name AS db_name, CASE WHEN open_mode LIKE ''READ WRITE%'' THEN 1 ELSE 0 END AS status FROM v$database WHERE cdb = ''NO''',
        'SERVER', 0, '0', '999',
        'Recolecta las PDBs activas (en arquitectura Multitenant CDB) o la base de datos única (Non-CDB) en Oracle'
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'ORACLE'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_versions'),
        'cat_versions',
        'SELECT version AS version FROM v$instance',
        'SERVER', 0, '0', '999',
        'Recolecta la versión exacta del motor desde V$INSTANCE en Oracle'
    )
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;


UPDATE fdw.cat_dbms
SET is_supported = TRUE
WHERE lower(dbms_code) = 'oracle'  
  AND is_driver_installed = FALSE;


-- Recompilar despachadores estáticos del núcleo para registrar el driver ORACLE
SELECT fdw.fn_rebuild_driver_dispatchers();

COMMIT;