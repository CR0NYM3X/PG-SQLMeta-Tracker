BEGIN; 

-- Link del proyecto: 
--  https://github.com/CR0NYM3X/pgAuditSimple/blob/main/SQL/pg_deploy_audit_dml.sql
--  https://github.com/CR0NYM3X/pgAuditSimple/blob/main/SQL/pg_generate_rollback.sql


CREATE SCHEMA IF NOT EXISTS audit;


-- DROP FUNCTION audit.pg_deploy_audit_dml;
CREATE OR REPLACE FUNCTION audit.pg_deploy_audit_dml(
    p_schema            text,
    p_table             text,
    p_pk_col            text,
    p_events            text DEFAULT 'all',
    p_audit_table_name  text DEFAULT NULL  -- Nueva mejora: Nombre personalizado
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
AS $deploy$
DECLARE
    v_pk_type      text;
    -- Lógica de nombre: Si p_audit_table_name es null, usa el estándar de esquema_tabla
    v_audit_table  text := COALESCE(p_audit_table_name, p_schema || '_' || p_table);
    v_trigger_func text := 'fn_trg_audit_' || v_audit_table;
    v_trunc_func   text := 'fn_trg_trunc_' || v_audit_table;
    v_sql          text;
    v_event_list   text := lower(p_events);
    v_old_audit_table text; -- Variable auxiliar para detectar cambios de tabla destino
    
    -- Variables nuevas para control de cambios e idempotencia
    v_inv_rec      RECORD;
    v_has_records  boolean;
BEGIN


 
    -- 1. Validar existencia de la tabla maestra y obtener tipo de PK (Duplicado analítico por orden original)
    SELECT data_type INTO v_pk_type
    FROM information_schema.columns
    WHERE table_schema = p_schema AND table_name = p_table AND column_name = p_pk_col;

    IF v_pk_type IS NULL THEN
        RAISE EXCEPTION 'La tabla o la columna PK no existen en %.%', p_schema, p_table;
    END IF;

    -- 2. Crear esquema audit si no existe
    CREATE SCHEMA IF NOT EXISTS audit;

    -- 2.1 Tabla de Inventario
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_tables WHERE schemaname = 'audit' AND tablename  = 'dml_inventory' ) THEN
        CREATE TABLE audit.dml_inventory (
            id_monitored    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            schema_name     text NOT NULL,
            table_name      text NOT NULL,
            audit_table_name  text NOT NULL,
            pk_column       text NOT NULL,
            events          text NOT NULL,
            deployed_at     timestamptz DEFAULT clock_timestamp(),
            deployed_by     text DEFAULT session_user,
            enabled BOOLEAN DEFAULT TRUE NOT NULL, -- Te permite activar o desactivar la auditoria gracias a una rule y una fun
            UNIQUE(schema_name, table_name)
        );
        COMMENT ON TABLE audit.dml_inventory IS 'Catálogo de tablas bajo monitoreo de auditoría DML.';
        CREATE INDEX IF NOT EXISTS idx_conf_monitored_lookup ON audit.dml_inventory (table_name, schema_name);


        v_sql := $sql$

            --- Funciona que permite activar y desactivar triggers 
            CREATE OR REPLACE FUNCTION audit.fn_apply_trigger_status(
                p_schema_name       TEXT,
                p_table_name        TEXT,
                p_audit_table_name  TEXT,
                p_events            TEXT,
                p_enabled           BOOLEAN
            ) RETURNS VOID 
            SECURITY DEFINER
            AS $$
            DECLARE
                v_action TEXT;
            BEGIN
                set client_min_messages = notice;
                
                v_action := CASE WHEN p_enabled THEN 'ENABLE' ELSE 'DISABLE' END;

                -- 1. Triggers DML (trg_audit_dml_...)
                EXECUTE format('ALTER TABLE %I.%I %s TRIGGER %I', 
                                p_schema_name,p_table_name, v_action, 'trg_audit_dml_' || p_audit_table_name);

                -- 2. Triggers TRUNCATE (trg_audit_trunc_...)
                -- Solo intentamos si los eventos incluyen ALL o TRUNCATE
                IF UPPER(p_events) = ANY(ARRAY['ALL', 'TRUNCATE']) THEN
                    EXECUTE format('ALTER TABLE %I.%I %s TRIGGER %I', 
                                    p_schema_name,p_table_name, v_action, 'trg_audit_trunc_' || p_audit_table_name);
                END IF;

                RAISE NOTICE 'Se  % los triggers de auditoria de la tabla %.%' , (case when p_enabled then 'Activo' else 'Desactivo' end ), p_schema_name, p_table_name ;
                RETURN;
            EXCEPTION 
                WHEN OTHERS THEN
                    RAISE NOTICE 'Error gestionando triggers para %: %', p_audit_table_name, SQLERRM;
                    RETURN;
            END;
            $$ LANGUAGE plpgsql;

            REVOKE EXECUTE ON FUNCTION audit.fn_apply_trigger_status(TEXT,TEXT,TEXT,TEXT,BOOLEAN) FROM PUBLIC;

            -- trigger modifica el estatus de un trigger 
            CREATE OR REPLACE FUNCTION audit.trg_fn_inventory_toggle()
            RETURNS TRIGGER AS $$
            BEGIN
                -- Solo actúa si el estado de 'enabled' cambió
                IF (NEW.enabled IS DISTINCT FROM OLD.enabled) THEN
                    PERFORM audit.fn_apply_trigger_status(
                        NEW.schema_name, 
                        NEW.table_name, 
                        NEW.audit_table_name,
                        NEW.events, 
                        NEW.enabled
                    );
                END IF;
                RETURN NEW;
            END;
            $$ LANGUAGE plpgsql;

            CREATE TRIGGER t_audit_inventory_toggle
            AFTER UPDATE ON audit.dml_inventory
            FOR EACH ROW
            EXECUTE FUNCTION audit.trg_fn_inventory_toggle();


        $sql$;

        EXECUTE v_sql;      

    END IF;


    -- 1. Validar existencia de la tabla maestra y obtener tipo de PK actual
    SELECT data_type INTO v_pk_type
    FROM information_schema.columns
    WHERE table_schema = p_schema AND table_name = p_table AND column_name = p_pk_col;

    IF v_pk_type IS NULL THEN
        RAISE EXCEPTION 'La tabla o la columna PK no existen en %.%', p_schema, p_table;
    END IF;

    -- 2. VALIDACIÓN: Impedir que otra tabla use el mismo nombre de auditoría
    IF EXISTS(
        SELECT 1 
        FROM audit.dml_inventory 
        WHERE audit_table_name = v_audit_table 
          AND (schema_name != p_schema OR table_name != p_table)
    ) THEN
        RAISE EXCEPTION 'La tabla de auditoría "audit.%" ya está asignada a otra tabla de origen. Por favor, elija otro nombre en el parámetro p_audit_table_name.', v_audit_table;
    END IF;

    -- 3. VALIDACIÓN DE IDEMPOTENCIA Y EVOLUCIÓN DE TIPO DE PK
    SELECT * INTO v_inv_rec 
    FROM audit.dml_inventory 
    WHERE schema_name = p_schema AND table_name = p_table;

    IF FOUND THEN
        -- CASO A: Es exactamente la misma configuración (No hay cambios)
        IF v_inv_rec.audit_table_name = v_audit_table 
           AND v_inv_rec.pk_column = p_pk_col 
           AND v_inv_rec.events = v_event_list THEN
            RETURN format('La auditoría para %s.%s ya existe con la misma configuración exacta. No se realizó ningún cambio.', p_schema, p_table);
        END IF;

        -- CASO B: Misma tabla destino, pero cambió la columna PK o su tipo de dato original mutó
        IF v_inv_rec.audit_table_name = v_audit_table AND (v_inv_rec.pk_column != p_pk_col OR v_inv_rec.pk_column = p_pk_col) THEN
            -- Verificar si la tabla física de auditoría ya existe y si tiene registros guardados
            IF EXISTS (SELECT 1 FROM pg_catalog.pg_tables WHERE schemaname = 'audit' AND tablename = v_audit_table) THEN
                EXECUTE format('SELECT EXISTS (SELECT 1 FROM audit.%I LIMIT 1)', v_audit_table) INTO v_has_records;
                
                IF v_has_records THEN
                    -- Si tiene registros, bloqueamos el cambio automático para proteger el histórico
                    IF v_inv_rec.pk_column != p_pk_col THEN
                        RAISE EXCEPTION 'No se puede cambiar la columna PK de "%" a "%" porque la tabla audit.% ya contiene registros históricos. Realice el cambio manualmente o use otra tabla destino.', v_inv_rec.pk_column, p_pk_col, v_audit_table;
                    ELSE
                        -- Mismo nombre de columna pero el tipo en la tabla maestra cambió (Ej: de INT a BIGINT)
                        -- Validamos si el tipo actual coincide con el de la tabla espejo para alertar al usuario
                        RAISE NOTICE 'La tabla de auditoría audit.% contiene registros. Si modificó el tipo de datos en la tabla origen, asegúrese de alterarlo manualmente en la tabla de auditoría.', v_audit_table;
                    END IF;
                ELSE
                    -- Si NO tiene registros, alteramos el tipo de id_origen de forma segura y transparente
                    EXECUTE format('ALTER TABLE audit.%I ALTER COLUMN id_origen TYPE %s USING id_origen::%s', v_audit_table, v_pk_type, v_pk_type);
                    RAISE NOTICE 'Se actualizó dinámicamente el tipo de la columna id_origen a % en audit.% porque la tabla está vacía.', v_pk_type, v_audit_table;
                END IF;
            END IF;
        END IF;
    END IF;


    -- 4. LÓGICA DE LIMPIEZA: Si la misma tabla cambia por completo su destino (Cambio de nombre de tabla espejo)
    SELECT audit_table_name INTO v_old_audit_table
    FROM audit.dml_inventory
    WHERE schema_name = p_schema AND table_name = p_table;

    IF v_old_audit_table IS NOT NULL AND v_old_audit_table != v_audit_table THEN
        -- Borramos los triggers viejos de la tabla origen para evitar conflictos antes del cambio
        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_dml_%s ON %I.%I', v_old_audit_table, p_schema, p_table);
        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_trunc_%s ON %I.%I', v_old_audit_table, p_schema, p_table);
        
        -- LIMPIEZA DE FUNCIONES HUÉRFANAS (Aporte del paso anterior)
        EXECUTE format('DROP FUNCTION IF EXISTS audit.%I()', 'fn_trg_audit_' || v_old_audit_table);
        EXECUTE format('DROP FUNCTION IF EXISTS audit.%I()', 'fn_trg_trunc_' || v_old_audit_table);
        
        RAISE NOTICE 'Cambio de destino detectado. Se removieron triggers y funciones de la tabla destino anterior. La tabla audit.% NO fue eliminada por seguridad.', v_old_audit_table;
    END IF;







    -- 2.2 Tabla de Exclusión de Aplicaciones
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_tables WHERE schemaname = 'audit' AND tablename  = 'excluded_apps_dml' ) THEN
        CREATE TABLE audit.excluded_apps_dml (
            app_name text PRIMARY KEY,
            description text,
            created_at timestamptz DEFAULT clock_timestamp()
        );
        CREATE INDEX IF NOT EXISTS idx_excluded_apps_dml ON audit.excluded_apps_dml (app_name);
    END IF;

    -- 2.3 Nueva Mejora: Tabla de Exclusión de Usuarios
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_tables WHERE schemaname = 'audit' AND tablename  = 'excluded_users_dml' ) THEN
        CREATE TABLE audit.excluded_users_dml (
            user_name text PRIMARY KEY,
            description text,
            created_at timestamptz DEFAULT clock_timestamp()
        );
        CREATE INDEX IF NOT EXISTS idx_excluded_users_dml ON audit.excluded_users_dml (user_name);
        
        -- Insertamos el usuario de sistema por defecto como ejemplo
        -- INSERT INTO audit.excluded_users_dml (user_name, description) VALUES ('postgres', 'Superusuario del sistema') ON CONFLICT DO NOTHING;
    END IF;

    -- 3. Crear tabla de auditoría espejo (Dynamic DML)
    v_sql := format($sql$
        CREATE TABLE IF NOT EXISTS audit.%I (
            id_log          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            id_origen       %s,
            operacion       text NOT NULL CHECK (operacion IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')),
            fecha_cambio    timestamptz NOT NULL DEFAULT clock_timestamp(),
            valor_anterior  jsonb,
            valor_nuevo     jsonb,
            usuario         text NOT NULL DEFAULT session_user,
            ip_cliente      text,
            query           text
        );
        COMMENT ON TABLE audit.%I IS 'Auditoría automática de la tabla %s.%s';
        $sql$, v_audit_table, v_pk_type, v_audit_table, p_schema, p_table);
    EXECUTE v_sql;

    -- 4. Generar Función de Trigger DML
    -- Mejora: Verifica tanto excluded_apps_dml como excluded_users_dml
    v_sql := format($sql$
        CREATE OR REPLACE FUNCTION audit.%I()
        RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $$
        DECLARE
            v_app_name  text := current_setting('application_name', true);
            v_user_name text := session_user;
            v_old_jsonb jsonb; v_new_jsonb jsonb;
            v_diff_old  jsonb := '{}'; v_diff_new  jsonb := '{}';
            v_query     text := current_query();
            v_ip        text := COALESCE(host(inet_client_addr()), '127.0.0.1');
        BEGIN
            -- Filtros de exclusión
            IF EXISTS (SELECT 1 FROM audit.excluded_apps_dml WHERE app_name = v_app_name) THEN RETURN COALESCE(NEW, OLD); END IF;
            IF EXISTS (SELECT 1 FROM audit.excluded_users_dml WHERE user_name = v_user_name) THEN RETURN COALESCE(NEW, OLD); END IF;

            IF TG_OP = 'INSERT' THEN
                INSERT INTO audit.%I (id_origen, operacion, valor_nuevo, usuario, ip_cliente, query)
                VALUES (NEW.%I, 'INSERT', to_jsonb(NEW), v_user_name, v_ip, v_query);
                RETURN NEW;
            ELSIF TG_OP = 'DELETE' THEN
                INSERT INTO audit.%I (id_origen, operacion, valor_anterior, usuario, ip_cliente, query)
                VALUES (OLD.%I, 'DELETE', to_jsonb(OLD), v_user_name, v_ip, v_query);
                RETURN OLD;
            ELSIF TG_OP = 'UPDATE' THEN
                v_old_jsonb := to_jsonb(OLD); v_new_jsonb := to_jsonb(NEW);
                SELECT jsonb_object_agg(key, value), jsonb_object_agg(key, (v_new_jsonb -> key))
                INTO v_diff_old, v_diff_new FROM jsonb_each(v_old_jsonb)
                WHERE (v_new_jsonb -> key) IS DISTINCT FROM value;
                IF v_diff_new IS NOT NULL THEN
                    INSERT INTO audit.%I (id_origen, operacion, valor_anterior, valor_nuevo, usuario, ip_cliente, query)
                    VALUES (OLD.%I, 'UPDATE', v_diff_old, v_diff_new, v_user_name, v_ip, v_query);
                END IF;
                RETURN NEW;
            END IF;
            RETURN NULL;
        EXCEPTION WHEN OTHERS THEN 
            RAISE WARNING 'Audit Error en %I: %%', SQLERRM; RETURN COALESCE(NEW, OLD);
        END; $$;
        $sql$, v_trigger_func, v_audit_table, p_pk_col, v_audit_table, p_pk_col, v_audit_table, p_pk_col, v_trigger_func);
    EXECUTE v_sql;


    -- 5. Montar Triggers finales según p_events
    EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_dml_%s ON %I.%I', v_audit_table, p_schema, p_table);
    EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_trunc_%s ON %I.%I', v_audit_table, p_schema, p_table);


    -- =========================================================================
    -- NUEVA MEJORA DE RECONFIGURACIÓN DE EVENTOS (Limpieza de funciones huérfanas)
    -- =========================================================================
    -- Si los nuevos eventos NO incluyen truncate, borramos la función de trigger de truncate vieja
    IF NOT (v_event_list = 'all' OR v_event_list ~ 'truncate') THEN
        EXECUTE format('DROP FUNCTION IF EXISTS audit.%I()', v_trunc_func);
    END IF;

    -- Si los nuevos eventos NO incluyen DMLs estándares (un escenario raro pero posible), borramos la función DML
    IF NOT (v_event_list = 'all' OR v_event_list ~ '(insert|update|delete)') THEN
        EXECUTE format('DROP FUNCTION IF EXISTS audit.%I()', v_trigger_func);
    END IF;
    -- =========================================================================



    IF v_event_list = 'all' OR v_event_list ~ '(insert|update|delete)' THEN
        DECLARE
            v_actual_events text := '';
        BEGIN
            IF v_event_list = 'all' THEN v_actual_events := 'INSERT OR UPDATE OR DELETE';
            ELSE
                IF v_event_list ~ 'insert' THEN v_actual_events := v_actual_events || 'INSERT OR '; END IF;
                IF v_event_list ~ 'update' THEN v_actual_events := v_actual_events || 'UPDATE OR '; END IF;
                IF v_event_list ~ 'delete' THEN v_actual_events := v_actual_events || 'DELETE OR '; END IF;
                v_actual_events := rtrim(v_actual_events, ' OR ');
            END IF;

            EXECUTE format('CREATE TRIGGER trg_audit_dml_%s AFTER %s ON %I.%I FOR EACH ROW EXECUTE FUNCTION audit.%I()',
                v_audit_table, v_actual_events, p_schema, p_table, v_trigger_func);
        END;
    END IF;

     -- 5. Generar Función de Trigger TRUNCATE
    IF v_event_list = 'all' OR v_event_list ~ 'truncate' THEN       
        v_sql := format($sql$
            CREATE OR REPLACE FUNCTION audit.%I()
            RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $$
            BEGIN
                -- Filtros de exclusión en Truncate
                IF EXISTS (SELECT 1 FROM audit.excluded_apps_dml WHERE app_name = current_setting('application_name', true)) THEN RETURN NULL; END IF;
                IF EXISTS (SELECT 1 FROM audit.excluded_users_dml WHERE user_name = session_user) THEN RETURN NULL; END IF;

                INSERT INTO audit.%I (id_origen, operacion, valor_anterior, usuario, ip_cliente, query)
                VALUES (NULL, 'TRUNCATE', jsonb_build_object('info', 'Tabla vaciada'), session_user, COALESCE(host(inet_client_addr()), '127.0.0.1'), current_query());
                RETURN NULL;
            END; $$;
            $sql$, v_trunc_func, v_audit_table);
        EXECUTE v_sql;

        EXECUTE format('CREATE TRIGGER trg_audit_trunc_%s AFTER TRUNCATE ON %I.%I FOR EACH STATEMENT EXECUTE FUNCTION audit.%I()',
            v_audit_table, p_schema, p_table, v_trunc_func);
    END IF;

    -- 6. REGISTRO EN TABLA DE CONTROL (Idempotente)
    INSERT INTO audit.dml_inventory (schema_name, table_name, audit_table_name, pk_column, events)
    VALUES (p_schema, p_table, v_audit_table, p_pk_col, v_event_list)
    ON CONFLICT (schema_name, table_name) 
    DO UPDATE SET 
        audit_table_name = EXCLUDED.audit_table_name,
        pk_column = EXCLUDED.pk_column,
        events = EXCLUDED.events,
        deployed_at = clock_timestamp(),
        deployed_by = session_user;

    RETURN format('Auditoría desplegada en audit.%s para la tabla %s.%s (Eventos: %s)', v_audit_table, p_schema, p_table, p_events);
END;
$deploy$;


-- Seguridad  Asegurar search_path
ALTER FUNCTION audit.pg_deploy_audit_dml(TEXT,TEXT,TEXT,TEXT,TEXT) SET search_path TO audit, public, pg_temp;

-- Revocar ejecución pública
REVOKE EXECUTE ON FUNCTION audit.pg_deploy_audit_dml(TEXT,TEXT,TEXT,TEXT,TEXT) FROM PUBLIC;



CREATE OR REPLACE FUNCTION audit.pg_generate_rollback(
    p_audit_table text,
    p_id_log      bigint
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
AS $body$
DECLARE
    r_audit       record;
    v_sql         text := '';
    v_cols        text := '';
    v_vals        text := '';
    v_updates     text := '';
    r_json        record;
    v_schema_orig text;
    v_table_orig  text;
    v_pk_col      text;
BEGIN
    -- 1. Obtener los metadatos de la tabla monitoreada
    SELECT schema_name, table_name, pk_column
    INTO v_schema_orig, v_table_orig, v_pk_col
    FROM audit.dml_inventory 
    WHERE audit_table_name = p_audit_table 
    LIMIT 1;



    IF NOT FOUND THEN
        RAISE EXCEPTION 'La tabla % no está registrada en dml_inventory', p_audit_table;
    END IF;

    -- 2. Obtener el registro de auditoría
    EXECUTE format('SELECT * FROM audit.%I WHERE id_log = $1', p_audit_table)
    INTO r_audit USING p_id_log;

    IF r_audit.id_log IS NULL THEN
        RAISE EXCEPTION 'No se encontró el id_log % en audit.%', p_id_log, p_audit_table;
    END IF;

    -- 3. Generar SQL según la operación original
    CASE r_audit.operacion
            WHEN 'DELETE' THEN
            -- USAMOS jsonb_each_text para evitar las dobles comillas en strings
            SELECT string_agg(format('%I', key), ', '),
                   string_agg(format('%L', value), ', ')
            INTO v_cols, v_vals
            FROM jsonb_each_text(r_audit.valor_anterior); -- <-- Cambiado a _text

            v_sql := format('INSERT INTO %I.%I (%s) VALUES (%s);', 
                            v_schema_orig, v_table_orig, v_cols, v_vals);

        WHEN 'UPDATE' THEN
            -- También aquí usamos _text para que el SET nombre = 'Empresa X' sea limpio
            SELECT string_agg(format('%I = %L', key, value), ', ')
            INTO v_updates
            FROM jsonb_each_text(r_audit.valor_anterior); -- <-- Cambiado a _text

            v_sql := format('UPDATE %I.%I SET %s WHERE %I = %L;', 
                            v_schema_orig, v_table_orig, v_updates, v_pk_col, r_audit.id_origen);

        WHEN 'INSERT' THEN
            v_sql := format('DELETE FROM %I.%I WHERE %I = %L;', 
                            v_schema_orig, v_table_orig, v_pk_col, r_audit.id_origen);

        WHEN 'TRUNCATE' THEN
            v_sql := '-- El ROLLBACK de TRUNCATE no es posible desde logs granulares. Use Backup de disco.';
    END CASE;

    RETURN v_sql;

EXCEPTION WHEN OTHERS THEN
    RETURN 'Error generando Rollback: ' || SQLERRM;
END;
$body$;

-- Seguridad  Asegurar search_path
ALTER FUNCTION audit.pg_generate_rollback(text, bigint) SET search_path TO audit, public, pg_temp;

-- Revocar ejecución pública
REVOKE EXECUTE ON FUNCTION audit.pg_generate_rollback(text, bigint) FROM PUBLIC;


COMMIT;
