/* =========================================================================================
   DRIVER PLUGIN  : MYSQL / MARIADB (Convención Determinista: dbms_code = 'MYSQL')
   ARCHIVO GITHUB : SQL/drivers/03_driver_mysql.sql
   PREREQUISITO   : CREATE EXTENSION IF NOT EXISTS mysql_fdw WITH SCHEMA fdw;
   OBJETOS        : fdw.fn_driver_mysql_version(TEXT)
                    fdw.sp_driver_mysql_exec(JSONB)
                    fdw.sp_driver_mysql_probe(JSONB)
========================================================================================= */

BEGIN;


DO $$
DECLARE
    v_ext_name TEXT := 'mysql_fdw'; -- Cambiar por: 'dblink' | 'tds_fdw' | 'mysql_fdw' | 'oracle_fdw'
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
   NOMBRE      : fdw.fn_driver_mysql_version
   ¿QUÉ HACE?  : Convierte una versión de texto de MySQL o MariaDB (ej. '8.0.36' o
                 '10.11.6-MariaDB') en un número entero grande (BIGINT) comparable para
                 validar compatibilidad de consultas por rango de versiones.
   ¿QUÉ RETORNA?:
                 Retorna un valor escalar de tipo BIGINT normalizado.
   FUNCIONAMIENTO:
                 Extrae mediante expresión regular el prefijo numérico inicial (descartando
                 sufijos de distribución como '-MariaDB' o '-ubuntu') y rellena cada uno de
                 los 3 segmentos (Major.Minor.Patch) con ceros a la izquierda (0, 3, 3).
   PARÁMETROS  :
   - p_version (TEXT | Default: '0'):
       Cadena de versión nativa reportada por MySQL o MariaDB
       (ej. '8.0.36', '10.11.6-MariaDB').
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_driver_mysql_version(p_version TEXT DEFAULT '0')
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
    -- 1. Extraer prefijo numérico limpio (soporta sufijos como -MariaDB o -ubuntu)
    v_clean_ver := COALESCE(NULLIF(substring(trim(p_version) FROM '^([0-9]+(?:\.[0-9]+)*)'), ''), '0');

    -- 2. Normalizar los 3 segmentos (Major.Minor.Patch) a BIGINT
    SELECT (
        coalesce(NULLIF(split_part(v_clean_ver, '.', 1), ''), '0')
        || lpad(coalesce(NULLIF(split_part(v_clean_ver, '.', 2), ''), '0'), 3, '0')
        || lpad(coalesce(NULLIF(split_part(v_clean_ver, '.', 3), ''), '0'), 3, '0')
    )::BIGINT
    INTO v_version_int;

    -- 3. Retornar entero normalizado comparable
    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_driver_mysql_version(TEXT) FROM PUBLIC;

COMMENT ON FUNCTION fdw.fn_driver_mysql_version(TEXT) IS
'¿QUÉ HACE?: Convierte una versión en texto de MySQL o MariaDB (ej. 8.0.36 o 10.11.6-MariaDB) en un número entero (BIGINT) comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT normalizado.
FUNCIONAMIENTO: Extrae los segmentos numéricos iniciales y rellena cada segmento con ceros a la izquierda.
PARÁMETROS:
- p_version (TEXT, default 0): Texto de la versión nativa reportada por MySQL/MariaDB.';



/* =========================================================================================
   NOMBRE      : fdw.sp_driver_mysql_exec
   ¿QUÉ HACE?  : Driver de ejecución remota para instancias MySQL y MariaDB mediante
                 mysql_fdw 1.2, soportando extracción directa en un solo paso o paginación
                 remota por bloques (LIMIT / OFFSET con pushdown nativo) y COMMIT por lote.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Inserta los registros extraídos en
                 la tabla destino local (ip_server VARCHAR(255) para soportar IP y DNS) y
                 registra cada lote/ejecución en fdw.log_exec_query.
   FUNCIONAMIENTO:
                 Descompone deterministamente la consulta en lista de columnas origen, tabla
                 física remota ([esquema.]tabla) y cláusula residual (WHERE / ORDER BY),
                 declara en la FOREIGN TABLE efímera las columnas físicas (excluyendo
                 literales constantes como 1 AS status) más las columnas usadas en
                 WHERE/ORDER BY para garantizar pushdown nativo completo en mysql_fdw 1.2,
                 ejecuta directo o paginado con COMMIT por lote insertando ip_server como
                 VARCHAR(255) y limpia los objetos efímeros.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con el contexto operativo validado (id_server, ip_text, port, auth_user,
       plain_password, db_name, id_query, target_schema, ingest_table, insert_cols,
       typed_cols_def, clean_query, fetch_batch_size, eff_delay_ms, batch_group_id,
       user_mapping, task_id, verbose).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_mysql_exec(IN p_ctx JSONB)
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

    v_srv_md5           TEXT;
    v_ftbl_md5          TEXT;
    v_norm_query        TEXT;
    v_upper_query       TEXT;
    v_pos_select        INT;
    v_pos_from          INT;
    v_select_part       TEXT;
    v_after_from        TEXT;
    v_from_target       TEXT;
    v_tail_clause       TEXT;
    v_remote_schema     TEXT;
    v_remote_table      TEXT;
    v_ftbl_cols_def     TEXT;
    v_outer_select_cols TEXT;
    v_debug_sql         TEXT;
    v_offset_rows       BIGINT := 0;

    v_sel_items         TEXT[];
    v_col_defs          TEXT[];
    v_declared_cols     TEXT[] := ARRAY[]::TEXT[];
    v_idx               INT;
    v_item              TEXT;
    v_src_expr          TEXT;
    v_col_type          TEXT;
    v_pos_as            INT;
    v_is_literal        BOOLEAN;
    v_tail_no_literals  TEXT;
    v_extra_col         TEXT;
BEGIN
    -- 1. Aislar entorno de ejecución y silenciar logs de sentencias con credenciales en RAM
    PERFORM pg_catalog.set_config('client_min_messages', CASE WHEN v_verbose THEN 'notice' ELSE 'warning' END, false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    -- 2. Normalizar espacios/saltos de línea y descomponer SELECT ... FROM ... [WHERE/ORDER BY] de forma determinista
    v_norm_query  := btrim(replace(replace(replace(v_clean_query, E'\r', ' '), E'\n', ' '), E'\t', ' '));
    WHILE position('  ' IN v_norm_query) > 0 LOOP
        v_norm_query := replace(v_norm_query, '  ', ' ');
    END LOOP;

    v_upper_query := upper(v_norm_query);
    v_pos_select  := position('SELECT ' IN v_upper_query);
    v_pos_from    := position(' FROM ' IN v_upper_query);

    IF v_pos_select <> 1 OR v_pos_from = 0 THEN
        v_err_msg := 'mysql_fdw requiere una consulta con formato SELECT <columnas> FROM [esquema.]<tabla_o_vista> [WHERE ...] [ORDER BY ...].';
        INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
        VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_db_name, 'ERROR', 0, v_err_msg, v_clean_query, clock_timestamp());
        COMMIT;
        RETURN;
    END IF;

    v_select_part := btrim(substring(v_norm_query FROM 8 FOR (v_pos_from - 8)));
    v_after_from  := btrim(substring(v_norm_query FROM (v_pos_from + 6)));

    IF position(' ' IN v_after_from) > 0 THEN
        v_from_target := replace(split_part(v_after_from, ' ', 1), '`', '');
        v_tail_clause := btrim(substring(v_after_from FROM (position(' ' IN v_after_from) + 1)));
    ELSE
        v_from_target := replace(v_after_from, '`', '');
        v_tail_clause := '';
    END IF;

    IF position('.' IN v_from_target) > 0 THEN
        v_remote_schema := split_part(v_from_target, '.', 1);
        v_remote_table  := split_part(v_from_target, '.', 2);
    ELSE
        v_remote_schema := v_db_name;
        v_remote_table  := v_from_target;
    END IF;

    -- 3. Construir columnas de FOREIGN TABLE (columnas físicas reales + columnas de WHERE/ORDER BY; literales van directo en SELECT externo)
    v_sel_items := string_to_array(v_select_part, ',');
    v_col_defs  := regexp_split_to_array(btrim(v_typed_cols_def), E',\\s*\\n');

    IF array_length(v_sel_items, 1) = array_length(v_col_defs, 1) THEN
        v_ftbl_cols_def     := '';
        v_outer_select_cols := '';
        FOR v_idx IN 1..array_length(v_col_defs, 1) LOOP
            v_item   := btrim(v_sel_items[v_idx]);
            v_pos_as := position(' AS ' IN upper(v_item));

            IF v_pos_as > 0 THEN
                v_src_expr := btrim(substring(v_item FROM 1 FOR (v_pos_as - 1)));
            ELSE
                v_src_expr := split_part(v_item, ' ', 1);
            END IF;

            -- Detectar si es un literal constante (número, texto entre comillas, NULL, TRUE/FALSE)
            v_is_literal := (
                v_src_expr ~ '^-?[0-9]+(\.[0-9]+)?$'
                OR v_src_expr ~ '^''.*''$'
                OR upper(v_src_expr) IN ('NULL', 'TRUE', 'FALSE')
            );

            IF v_is_literal THEN
                -- Los literales no existen en MySQL: se proyectan directo en el SELECT de PostgreSQL
                v_outer_select_cols := v_outer_select_cols
                    || CASE WHEN v_idx > 1 THEN ', ' ELSE '' END
                    || v_src_expr;
            ELSE
                v_src_expr      := replace(v_src_expr, '`', '');
                v_col_type      := btrim(substring(btrim(v_col_defs[v_idx]) FROM (position(' ' IN btrim(v_col_defs[v_idx])) + 1)));
                v_declared_cols := array_append(v_declared_cols, lower(v_src_expr));

                v_ftbl_cols_def := v_ftbl_cols_def
                    || CASE WHEN v_ftbl_cols_def <> '' THEN E',\n' ELSE '' END
                    || format('    %I %s', v_src_expr, v_col_type);

                v_outer_select_cols := v_outer_select_cols
                    || CASE WHEN v_idx > 1 THEN ', ' ELSE '' END
                    || format('%I', v_src_expr);
            END IF;
        END LOOP;

        -- Añadir columnas referenciadas en WHERE / ORDER BY que no vengan en la proyección SELECT
        IF v_tail_clause <> '' THEN
            v_tail_no_literals := regexp_replace(replace(v_tail_clause, '`', ''), '''[^'']*''', '''''', 'g');
            FOR v_extra_col IN
                SELECT DISTINCT lower(m[1])
                FROM regexp_matches(v_tail_no_literals, '\m([A-Za-z_][A-Za-z0-9_]*)\M', 'g') AS m
                WHERE upper(m[1]) NOT IN (
                    'WHERE', 'AND', 'OR', 'NOT', 'IN', 'IS', 'NULL', 'LIKE', 'ILIKE', 'BETWEEN',
                    'ORDER', 'BY', 'ASC', 'DESC', 'LIMIT', 'OFFSET', 'TRUE', 'FALSE', 'BINARY'
                )
            LOOP
                IF NOT (v_extra_col = ANY(v_declared_cols)) THEN
                    v_declared_cols := array_append(v_declared_cols, v_extra_col);
                    v_ftbl_cols_def := v_ftbl_cols_def
                        || CASE WHEN v_ftbl_cols_def <> '' THEN E',\n' ELSE '' END
                        || format('    %I TEXT', v_extra_col);
                END IF;
            END LOOP;
        END IF;
    ELSE
        v_ftbl_cols_def     := v_typed_cols_def;
        v_outer_select_cols := v_insert_cols;
    END IF;

    -- 4. Generar identificadores MD5 únicos para objetos efímeros mysql_fdw y preparar SQL forense enmascarado
    v_srv_md5  := md5(format('MY_S|%s|%s|%s|%s|%s', v_id_server, v_id_query, v_remote_schema, pg_backend_pid(), random()));
    v_ftbl_md5 := md5(format('MY_T|%s|%s|%s|%s|%s', v_id_server, v_id_query, v_remote_schema, pg_backend_pid(), random()));

    v_debug_sql := format($sql$
CREATE SERVER %I FOREIGN DATA WRAPPER mysql_fdw OPTIONS (host %L, port %L);
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password '*********');
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (dbname %L, table_name %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::VARCHAR(255), %s::INT, %s FROM "fdw".%I %s;
    $sql$,
        v_srv_md5, v_ip_text, v_port::TEXT,
        v_user_mapping, v_srv_md5, v_auth_user,
        v_ftbl_md5, v_ftbl_cols_def, v_srv_md5, v_remote_schema, v_remote_table,
        v_target_schema, v_ingest_table, v_insert_cols,
        v_ip_text, v_port, v_outer_select_cols, v_ftbl_md5, v_tail_clause
    );

    IF v_verbose THEN
        RAISE NOTICE '[MYSQL-FDW] Creando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%" (%.%)',
            v_srv_md5, v_ftbl_md5, v_remote_schema, v_remote_table;
    END IF;

    -- 5. Crear SERVER, USER MAPPING y FOREIGN TABLE efímeros en fdw
    BEGIN
        EXECUTE format(
            'CREATE SERVER %I FOREIGN DATA WRAPPER mysql_fdw OPTIONS (host %L, port %L);',
            v_srv_md5, v_ip_text, v_port::TEXT
        );
        EXECUTE format(
            'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);',
            v_user_mapping, v_srv_md5, v_auth_user, v_plain_password
        );
        EXECUTE format($sql$
            CREATE FOREIGN TABLE "fdw".%I (
%s
            ) SERVER %I OPTIONS (
                dbname %L,
                table_name %L
            );
        $sql$, v_ftbl_md5, v_ftbl_cols_def, v_srv_md5, v_remote_schema, v_remote_table);
    EXCEPTION
        WHEN QUERY_CANCELED THEN
            v_err_msg := SQLERRM;
            IF v_verbose THEN
                RAISE WARNING '[MYSQL-FDW] Cancelado creando objetos efímeros: %', v_err_msg;
            END IF;
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (v_task_id, CASE WHEN v_fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, v_id_server, v_id_query, v_remote_schema, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
        WHEN OTHERS THEN
            v_err_msg := SQLERRM;
            IF v_verbose THEN
                RAISE WARNING '[MYSQL-FDW] Error creando objetos efímeros: %', v_err_msg;
            END IF;
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (v_task_id, CASE WHEN v_fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, v_id_server, v_id_query, v_remote_schema, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
    END;

    COMMIT;

    -- 6. Ejecutar extracción paginada (LIMIT/OFFSET con pushdown) vs extracción directa (Single-Shot)
    IF v_fetch_batch_size > 0 THEN
        IF v_verbose THEN
            RAISE NOTICE '[MYSQL-PAGED] Iniciando paginación remota (LIMIT/OFFSET) -> group_id=%', v_batch_group_id;
        END IF;

        LOOP
            v_fetch_seq   := v_fetch_seq + 1;
            v_batch_start := clock_timestamp();
            v_rows_batch  := 0;

            BEGIN
                EXECUTE format($sql$
                    INSERT INTO %I.%I (ip_server, port, %s)
                    SELECT %L::VARCHAR(255), %s::INT, %s
                    FROM "fdw".%I
                    %s
                    LIMIT %s OFFSET %s;
                $sql$,
                    v_target_schema, v_ingest_table, v_insert_cols,
                    v_ip_text, v_port, v_outer_select_cols,
                    v_ftbl_md5,
                    v_tail_clause,
                    v_fetch_batch_size, v_offset_rows
                );
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                v_offset_rows     := v_offset_rows + v_rows_batch;
                v_total_rows_term := v_total_rows_term + v_rows_batch;
                v_is_last         := (v_rows_batch < v_fetch_batch_size);

                INSERT INTO fdw.log_exec_query (
                    task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                    status, rows_affected, error_msg, query_exec, start_time
                ) VALUES (
                    v_task_id, v_batch_group_id, v_fetch_seq, v_is_last, v_id_server, v_id_query, v_remote_schema,
                    'OK', v_rows_batch, NULL, NULL, v_batch_start
                );
            EXCEPTION
                WHEN QUERY_CANCELED THEN
                    v_err_msg := SQLERRM;
                    IF v_verbose THEN
                        RAISE WARNING '[MYSQL-PAGED] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_remote_schema, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                    COMMIT;
                    EXIT;
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF v_verbose THEN
                        RAISE WARNING '[MYSQL-PAGED] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (v_task_id, v_batch_group_id, v_fetch_seq, TRUE, v_id_server, v_id_query, v_remote_schema, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                    COMMIT;
                    EXIT;
            END;

            COMMIT;

            IF v_verbose THEN
                RAISE NOTICE '[MYSQL-PAGED] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                    v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
            END IF;

            EXIT WHEN v_is_last;

            IF v_eff_delay_ms > 0 THEN
                IF v_verbose THEN
                    RAISE NOTICE '[MYSQL-PAGED] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                END IF;
                PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
            END IF;
        END LOOP;
    ELSE
        v_batch_start := clock_timestamp();

        IF v_verbose THEN
            RAISE NOTICE '[MYSQL-DIRECT] Ejecutando extracción directa (Single-Shot)...';
        END IF;

        BEGIN
            EXECUTE format($sql$
                INSERT INTO %I.%I (ip_server, port, %s)
                SELECT %L::VARCHAR(255), %s::INT, %s
                FROM "fdw".%I
                %s;
            $sql$,
                v_target_schema, v_ingest_table, v_insert_cols,
                v_ip_text, v_port, v_outer_select_cols,
                v_ftbl_md5,
                v_tail_clause
            );
            GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

            INSERT INTO fdw.log_exec_query (
                task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                status, rows_affected, error_msg, query_exec, start_time
            ) VALUES (
                v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_remote_schema,
                'OK', v_rows_batch, NULL, NULL, v_batch_start
            );

            IF v_verbose THEN
                RAISE NOTICE '[MYSQL-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
            END IF;
        EXCEPTION
            WHEN QUERY_CANCELED THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[MYSQL-DIRECT] Cancelado: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_remote_schema, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            WHEN OTHERS THEN
                v_err_msg := SQLERRM;
                IF v_verbose THEN
                    RAISE WARNING '[MYSQL-DIRECT] Error: %', v_err_msg;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (v_task_id, NULL, 0, TRUE, v_id_server, v_id_query, v_remote_schema, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
        END;

        COMMIT;
    END IF;

    -- 7. Destruir objetos efímeros MD5
    IF v_verbose THEN
        RAISE NOTICE '[MYSQL-FDW] Limpiando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
    END IF;

    BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
    COMMIT;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_mysql_exec(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_mysql_exec(JSONB) IS
'¿QUÉ HACE?: Driver de ejecución remota para MySQL y MariaDB mediante mysql_fdw 1.2 en modo directo o paginado por lotes con pushdown nativo.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Inserta los datos (con ip_server VARCHAR(255) para IP/DNS) en la tabla destino y audita en fdw.log_exec_query.
FUNCIONAMIENTO: Descompone deterministamente la consulta, declara columnas físicas y de filtrado (excluyendo literales constantes como 1 AS status) en la FOREIGN TABLE efímera, ejecuta directo o paginado con COMMIT por lote y limpia recursos.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto operativo empaquetado por fdw.sp_execute_remote_query.';


/* =========================================================================================
   NOMBRE      : fdw.sp_driver_mysql_probe
   ¿QUÉ HACE?  : Sonda ligera de conectividad para verificar que el servidor MySQL / MariaDB
                 y el esquema destino respondan correctamente vía mysql_fdw.
   ¿QUÉ RETORNA?:
                 No aplica (Procedimiento almacenado). Finaliza sin error si responde o limpia
                 los objetos efímeros y propaga la excepción hacia fdw.sp_worker_db_probe.
   FUNCIONAMIENTO:
                 Crea un SERVER, USER MAPPING y FOREIGN TABLE efímeros identificados por MD5
                 sobre mysql_fdw mapeando la vista de sistema information_schema.schemata,
                 consulta si el esquema destino existe y elimina los objetos con CASCADE.
   PARÁMETROS  :
   - p_ctx (JSONB | Obligatorio):
       Objeto JSONB con los parámetros de conexión (id_server, ip_text, port, db_name,
       auth_user, plain_password, user_mapping).
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_driver_mysql_probe(IN p_ctx JSONB)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv_md5      TEXT;
    v_ftbl_md5     TEXT;
    v_user_mapping TEXT := p_ctx ->> 'user_mapping';
    v_found        INT;
BEGIN
    -- 1. Aislar search_path y generar identificadores MD5 efímeros
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    v_srv_md5  := md5(format('MYP_S|%s|%s|%s|%s', (p_ctx ->> 'id_server')::INT, p_ctx ->> 'db_name', pg_backend_pid(), random()));
    v_ftbl_md5 := md5(format('MYP_T|%s|%s|%s|%s', (p_ctx ->> 'id_server')::INT, p_ctx ->> 'db_name', pg_backend_pid(), random()));

    -- 2. Crear objetos efímeros mysql_fdw sobre information_schema.schemata y validar acceso
    BEGIN
        EXECUTE format(
            'CREATE SERVER %I FOREIGN DATA WRAPPER mysql_fdw OPTIONS (host %L, port %L);',
            v_srv_md5, p_ctx ->> 'ip_text', p_ctx ->> 'port'
        );
        EXECUTE format(
            'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);',
            v_user_mapping, v_srv_md5, p_ctx ->> 'auth_user', p_ctx ->> 'plain_password'
        );
        EXECUTE format(
            'CREATE FOREIGN TABLE "fdw".%I (schema_name VARCHAR(64)) SERVER %I OPTIONS (dbname ''information_schema'', table_name ''schemata'');',
            v_ftbl_md5, v_srv_md5
        );

        EXECUTE format('SELECT 1 FROM "fdw".%I WHERE lower(schema_name) = lower(%L) LIMIT 1;', v_ftbl_md5, p_ctx ->> 'db_name')
        INTO v_found;

        EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5);

        IF v_found IS NULL THEN
            RAISE EXCEPTION 'El esquema/base de datos "%" no es accesible en MySQL (%:%).', p_ctx ->> 'db_name', p_ctx ->> 'ip_text', p_ctx ->> 'port';
        END IF;
    EXCEPTION WHEN OTHERS THEN
        IF v_srv_md5 IS NOT NULL THEN
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        END IF;
        RAISE;
    END;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_driver_mysql_probe(JSONB) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_driver_mysql_probe(JSONB) IS
'¿QUÉ HACE?: Sonda ligera de conectividad para esquemas/bases de datos MySQL / MariaDB mediante mysql_fdw.
¿QUÉ RETORNA?: No aplica (Procedimiento almacenado). Lanza excepción si la conexión o el esquema fallan y limpia los objetos efímeros.
FUNCIONAMIENTO: Mapea information_schema.schemata mediante objetos efímeros MD5, verifica acceso al esquema destino y limpia con CASCADE.
PARÁMETROS:
- p_ctx (JSONB, obligatorio): Contexto de conexión empaquetado por fdw.sp_worker_db_probe.';

-- Auto-registro del motor en fdw.cat_dbms
INSERT INTO fdw.cat_dbms (
    name, dbms_code, default_port, default_db, fallback_version, is_supported
) VALUES (
    'MYSQL',
    'MYSQL',
    3306,
    'information_schema',
    '8.0',
    EXISTS (SELECT 1 FROM pg_catalog.pg_foreign_data_wrapper WHERE fdwname = 'mysql_fdw')
)
ON CONFLICT (name) DO UPDATE
SET dbms_code        = EXCLUDED.dbms_code,
    default_port     = EXCLUDED.default_port,
    default_db       = EXCLUDED.default_db,
    fallback_version = EXCLUDED.fallback_version,
    is_supported     = EXCLUDED.is_supported;

-- Consultas base de Discovery para MySQL (mapeando tablas de sistema nativas sin subconsultas)
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec, fetch_batch_size, min_version, max_version, description
)
VALUES
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'MYSQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_databases'),
        'cat_databases',
        'SELECT schema_name AS db_name, 1 AS status FROM information_schema.schemata WHERE schema_name NOT IN (''information_schema'',''mysql'',''performance_schema'',''sys'')',
        'SERVER', 0, '0', '999',
        'Recolecta las bases de datos de usuario en MySQL desde information_schema.schemata'
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'MYSQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_versions'),
        'cat_versions',
        'SELECT variable_value AS version FROM performance_schema.global_variables WHERE variable_name = ''version''',
        'SERVER', 0, '0', '999',
        'Recolecta la versión exacta de MySQL desde performance_schema.global_variables'
    )
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;


UPDATE fdw.cat_dbms
SET is_supported = TRUE
WHERE lower(dbms_code) = 'mysql' 
  AND is_driver_installed = FALSE;

-- Recompilar despachadores estáticos del núcleo para registrar y certificar el driver MYSQL
SELECT fdw.fn_rebuild_driver_dispatchers();

COMMIT;