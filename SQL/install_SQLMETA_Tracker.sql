BEGIN;



CREATE SCHEMA IF NOT EXISTS prttb;

-- 1. ENUM for Partition Interval (Upgraded with HOURLY support)
CREATE TYPE prttb.partition_interval AS ENUM (
    'HOURLY',
    'DAILY',
    'MONTHLY'
);

-- 2. Partition Policy Control Table 
CREATE TABLE prttb.ctl_partition_policy (
    id_policy SERIAL PRIMARY KEY,
    target_schema VARCHAR(100) NOT NULL,
    target_table VARCHAR(100) NOT NULL,
    part_interval prttb.partition_interval NOT NULL DEFAULT 'MONTHLY',
    retention_period INTERVAL NOT NULL DEFAULT '6 mons',
    pre_create_amount INT NOT NULL DEFAULT 2, -- Hours/Days/Months ahead to pre-create
    date_insert TIMESTAMPTZ DEFAULT clock_timestamp(),
    UNIQUE(target_schema, target_table)
);

-- 3. Unified Partition Management Log 
CREATE TABLE prttb.log_partition_management (
    id_log BIGSERIAL PRIMARY KEY,
    action_type VARCHAR(20) NOT NULL, -- 'CREATE', 'DROP', 'ERROR', 'CHECK_OK'
    target_schema VARCHAR(100) NOT NULL,
    target_table VARCHAR(100) NOT NULL,
    partition_name VARCHAR(200),
    query_executed TEXT,
    error_message TEXT,
    date_insert TIMESTAMPTZ DEFAULT clock_timestamp()
);


-- ==============================================================================
-- FUNCTION: prttb.fn_maintenance_partitions
-- DESCRIPTION: Autonomous engine for HOURLY/DAILY/MONTHLY partition creation and purging.
-- SECURITY: Strictly bound to prttb schema. Revoked from PUBLIC.
-- ==============================================================================
CREATE OR REPLACE FUNCTION prttb.fn_maintenance_partitions(p_verbose BOOLEAN DEFAULT FALSE)
RETURNS VOID 
LANGUAGE plpgsql
SECURITY DEFINER
SET client_min_messages = 'notice'
SET search_path TO prttb, public, pg_temp
AS $$
DECLARE
    rec RECORD;
    v_part_name VARCHAR;
    v_start_time TIMESTAMP;
    v_end_time TIMESTAMP;
    v_dynamic_sql TEXT;
    v_loop_idx INT;
    v_drop_record RECORD;
    
    -- Telemetry counter for the Heartbeat logic
    v_action_count INT := 0; 
BEGIN
    IF p_verbose THEN RAISE NOTICE 'Starting Partition Maintenance Protocol...'; END IF;

    -- [1] PHASE: AUTO-CREATION OF FUTURE PARTITIONS
    FOR rec IN SELECT target_schema, target_table, part_interval, pre_create_amount FROM prttb.ctl_partition_policy LOOP
        
        -- Loop to pre-create N partitions into the future
        FOR v_loop_idx IN 0..rec.pre_create_amount LOOP
            
            IF rec.part_interval = 'MONTHLY' THEN
                v_start_time := DATE_TRUNC('month', CURRENT_TIMESTAMP + (v_loop_idx || ' month')::INTERVAL);
                v_end_time   := v_start_time + INTERVAL '1 month';
                v_part_name  := format('%s_%s_%s', rec.target_schema, rec.target_table, to_char(v_start_time, 'YYYY_MM'));
                
            ELSIF rec.part_interval = 'DAILY' THEN
                v_start_time := DATE_TRUNC('day', CURRENT_TIMESTAMP + (v_loop_idx || ' day')::INTERVAL);
                v_end_time   := v_start_time + INTERVAL '1 day';
                v_part_name  := format('%s_%s_%s', rec.target_schema, rec.target_table, to_char(v_start_time, 'YYYY_MM_DD'));
                
            ELSIF rec.part_interval = 'HOURLY' THEN
                v_start_time := DATE_TRUNC('hour', CURRENT_TIMESTAMP + (v_loop_idx || ' hour')::INTERVAL);
                v_end_time   := v_start_time + INTERVAL '1 hour';
                v_part_name  := format('%s_%s_%s', rec.target_schema, rec.target_table, to_char(v_start_time, 'YYYY_MM_DD_HH24'));
            END IF;

            -- Check if partition already exists in the catalog
            IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'prttb' AND c.relname = v_part_name) THEN
                BEGIN
                    v_dynamic_sql := format(
                        'CREATE TABLE prttb.%I PARTITION OF %I.%I FOR VALUES FROM (%L) TO (%L);', 
                        v_part_name, rec.target_schema, rec.target_table, v_start_time, v_end_time
                    );
                    
                    EXECUTE v_dynamic_sql;
                    
                    INSERT INTO prttb.log_partition_management (action_type, target_schema, target_table, partition_name, query_executed)
                    VALUES ('CREATE', rec.target_schema, rec.target_table, v_part_name, v_dynamic_sql);
                    
                    -- Increment action counter
                    v_action_count := v_action_count + 1;
                    
                    IF p_verbose THEN RAISE NOTICE '[CREATED] Partition: prttb.%', v_part_name; END IF;
                EXCEPTION WHEN OTHERS THEN
                    INSERT INTO prttb.log_partition_management (action_type, target_schema, target_table, partition_name, error_message)
                    VALUES ('ERROR', rec.target_schema, rec.target_table, v_part_name, SQLERRM);
                    v_action_count := v_action_count + 1;
                END;
            END IF;
        END LOOP;
    END LOOP;

    -- [2] PHASE: PURGING OF EXPIRED PARTITIONS
    FOR v_drop_record IN 
        SELECT 
            npar.nspname AS parent_schema,
            cpar.relname AS parent_table,
            nrel.nspname AS child_schema,
            crel.relname AS child_table,
            p.part_interval,
            CASE 
                WHEN p.part_interval = 'MONTHLY' THEN to_timestamp(substring(crel.relname FROM '(\d{4}_\d{2})$'), 'YYYY_MM')
                WHEN p.part_interval = 'DAILY'   THEN to_timestamp(substring(crel.relname FROM '(\d{4}_\d{2}_\d{2})$'), 'YYYY_MM_DD')
                WHEN p.part_interval = 'HOURLY'  THEN to_timestamp(substring(crel.relname FROM '(\d{4}_\d{2}_\d{2}_\d{2})$'), 'YYYY_MM_DD_HH24')
            END AS part_timestamp,
            (CURRENT_TIMESTAMP - p.retention_period) AS expiration_timestamp
        FROM pg_inherits i
        JOIN pg_class cpar ON i.inhparent = cpar.oid
        JOIN pg_namespace npar ON cpar.relnamespace = npar.oid
        JOIN pg_class crel ON i.inhrelid = crel.oid
        JOIN pg_namespace nrel ON crel.relnamespace = nrel.oid
        JOIN prttb.ctl_partition_policy p ON npar.nspname = p.target_schema AND cpar.relname = p.target_table
    LOOP
        IF v_drop_record.part_timestamp IS NOT NULL AND v_drop_record.part_timestamp < v_drop_record.expiration_timestamp THEN
            BEGIN
                v_dynamic_sql := format('DROP TABLE %I.%I;', v_drop_record.child_schema, v_drop_record.child_table);
                EXECUTE v_dynamic_sql;
                
                INSERT INTO prttb.log_partition_management (action_type, target_schema, target_table, partition_name, query_executed)
                VALUES ('DROP', v_drop_record.parent_schema, v_drop_record.parent_table, v_drop_record.child_table, v_dynamic_sql);
                
                -- Increment action counter
                v_action_count := v_action_count + 1;
                
                IF p_verbose THEN RAISE NOTICE '[DROPPED] Expired Partition: %.%', v_drop_record.child_schema, v_drop_record.child_table; END IF;
            EXCEPTION WHEN OTHERS THEN
                INSERT INTO prttb.log_partition_management (action_type, target_schema, target_table, partition_name, error_message)
                VALUES ('ERROR', v_drop_record.parent_schema, v_drop_record.parent_table, v_drop_record.child_table, SQLERRM);
                v_action_count := v_action_count + 1;
            END;
        END IF;
    END LOOP;

    -- [3] PHASE: HEARTBEAT LOGGING (If no actions were taken)
    IF v_action_count = 0 THEN
        INSERT INTO prttb.log_partition_management (action_type, target_schema, target_table, partition_name, query_executed)
        VALUES ('CHECK_OK', 'SYSTEM', 'ALL_POLICIES', 'NO_PARTITIONS_AFFECTED', 'Routine maintenance verified all partitions are up to date.');
        
        IF p_verbose THEN RAISE NOTICE '[HEARTBEAT] No partitions required creation or purging. System is up to date.'; END IF;
    END IF;

    IF p_verbose THEN RAISE NOTICE 'Partition Maintenance Protocol Completed.'; END IF;
END;
$$;

REVOKE EXECUTE ON FUNCTION prttb.fn_maintenance_partitions(BOOLEAN) FROM public;

-- ==============================================================================
-- FUNCTION: prttb.fn_register_partition_policy
-- DESCRIPTION: Safely registers or updates a partition policy for a target table.
-- VALIDATION: Cross-references the pg_catalog to ensure the target table is 
--             actually a native partitioned table before accepting the policy.
-- SECURITY: Zero Trust constraints applied. Revoked from PUBLIC.
-- ==============================================================================
-- ==============================================================================
-- FUNCTION: prttb.fn_register_partition_policy (PATCHED)
-- ==============================================================================
CREATE OR REPLACE FUNCTION prttb.fn_register_partition_policy(
    p_target_schema VARCHAR,
    p_target_table VARCHAR,
    p_part_interval prttb.partition_interval DEFAULT 'MONTHLY',
    p_retention_period INTERVAL DEFAULT '6 mons',
    p_pre_create_amount INT DEFAULT 2
) RETURNS TEXT 
LANGUAGE plpgsql
SECURITY DEFINER
SET client_min_messages = 'notice'
SET search_path TO prttb, public, pg_temp
AS $$
DECLARE
    v_is_partitioned BOOLEAN;
BEGIN
    -- [1] Structural Validation
    SELECT EXISTS (
        SELECT 1 
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_partitioned_table pt ON pt.partrelid = c.oid
        WHERE n.nspname = p_target_schema 
          AND c.relname = p_target_table
    ) INTO v_is_partitioned;

    IF NOT v_is_partitioned THEN
        RAISE EXCEPTION 'VALIDATION FAILED: Table %.% does not exist or is not natively partitioned.', p_target_schema, p_target_table;
    END IF;

    -- [2] Upsert Logic
    INSERT INTO prttb.ctl_partition_policy (
        target_schema, target_table, part_interval, retention_period, pre_create_amount
    ) VALUES (
        p_target_schema, p_target_table, p_part_interval, p_retention_period, p_pre_create_amount
    )
    ON CONFLICT (target_schema, target_table) DO UPDATE 
    SET 
        part_interval = EXCLUDED.part_interval,
        retention_period = EXCLUDED.retention_period,
        pre_create_amount = EXCLUDED.pre_create_amount,
        date_insert = clock_timestamp();

    -- [FIX]: Swapped %.% for %I.%I to comply with PostgreSQL format() rules
    RETURN format('SUCCESS: Partition policy registered/updated for %I.%I', p_target_schema, p_target_table);
END;
$$;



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




/* =========================================================================================
   NOMBRE      : fdw.pg_tcpcheck
   Link del proyecto: https://github.com/CR0NYM3X/pg_tcpcheck
   
   ¿QUÉ HACE?  : Comprueba a nivel de red (TCP) si uno o varios servidores remotos tienen su
                 puerto abierto y están respondiendo antes de intentar conectarse por SQL.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA con 4 columnas por cada servidor evaluado:
                 • ip (INET): Dirección IP del servidor probado.
                 • port (INTEGER): Puerto TCP evaluado.
                 • status_connect (BOOLEAN): TRUE si el puerto respondió, FALSE si falló o agotó tiempo.
                 • latency_ms (NUMERIC): Tiempo de respuesta de red en milisegundos.
   FUNCIONAMIENTO:
                 Ejecuta una prueba rápida de socket TCP desde el sistema operativo (/dev/tcp)
                 contra cada dirección IP y puerto indicado dentro de la lista, respetando el
                 tiempo máximo de espera configurado.

   PARÁMETROS  :
   - p_targets (TEXT | Obligatorio):
       Lista de servidores a probar separados por coma (ej. '10.0.0.1:5432,10.0.0.2:1433').
       Si algún servidor no incluye puerto, usará el valor de p_default_port.

   - p_default_port (INTEGER | Default: 5432):
       Puerto TCP que se usará por defecto para los destinos que no especifiquen puerto en p_targets.

   - p_timeout (INTEGER | Default: 2):
       Tiempo máximo en segundos que esperará la prueba antes de dar el puerto por cerrado
       o inalcanzable (rango permitido: 1 a 30 segundos).

   - p_log_level (TEXT | Default: 'notice'):
       Nivel de mensajes en consola durante la prueba ('debug5'..'debug1', 'log', 'notice',
       'warning' o 'error'). Usa 'error' cuando se invoca desde procesos silenciosos.
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.pg_tcpcheck(
    p_targets      TEXT,
    p_default_port INTEGER DEFAULT 5432,
    p_timeout      INTEGER DEFAULT 2,
    p_log_level    TEXT    DEFAULT 'notice'
)
RETURNS TABLE (
    ip             INET,
    port           INTEGER,
    status_connect BOOLEAN,
    latency_ms     NUMERIC(10,2)
)
LANGUAGE plpgsql
SET search_path = pg_temp, fdw, pg_catalog
SECURITY DEFINER
AS $$
DECLARE
    v_target_item TEXT;
    v_raw_host    TEXT;
    v_raw_port    TEXT;
    v_shell_cmd   TEXT;
    v_success     INTEGER;
    v_t0          TIMESTAMPTZ;
BEGIN
    -- 1. Validar nivel de log permitido y timeout seguro
    IF LOWER(p_log_level) NOT IN ('debug5', 'debug4', 'debug3', 'debug2', 'debug1', 'log', 'notice', 'warning', 'error') THEN
        RAISE EXCEPTION 'Nivel de log "%" no válido. Use: debug5..1, log, notice, warning o error.', p_log_level;
    END IF;

    IF p_timeout IS NULL OR p_timeout < 1 OR p_timeout > 30 THEN
        RAISE EXCEPTION 'Timeout TCP inválido (%). Debe estar entre 1 y 30 segundos.', p_timeout;
    END IF;

    -- 2. Aplicar configuración de log localmente para esta función
    PERFORM pg_catalog.set_config('client_min_messages', LOWER(p_log_level), true);

    -- 3. Crear tabla temporal en pg_temp (Silenciamos cualquier aviso de creación con 'error')
    PERFORM pg_catalog.set_config('client_min_messages', 'error', true);
    DROP TABLE IF EXISTS pg_temp.tmp_tcp_check_result;
    CREATE TEMP TABLE pg_temp.tmp_tcp_check_result (res INTEGER);
    PERFORM pg_catalog.set_config('client_min_messages', LOWER(p_log_level), true);

    -- 4. Procesar targets
    FOR v_target_item IN 
        SELECT unnest(string_to_array(replace(p_targets, ' ', ''), ','))
    LOOP
        v_raw_host := NULL;
        v_raw_port := NULL;

        IF v_target_item ~ ':' THEN
            v_raw_host := split_part(v_target_item, ':', 1);
            v_raw_port := split_part(v_target_item, ':', 2);
        ELSE
            v_raw_host := v_target_item;
            v_raw_port := p_default_port::TEXT;
        END IF;

        -- Validación estricta de IP/Puerto (previene inyección en bash)
        BEGIN
            ip   := v_raw_host::INET;
            port := v_raw_port::INTEGER;
            IF port < 1 OR port > 65535 THEN
                RAISE EXCEPTION 'Puerto fuera de rango';
            END IF;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Formato inválido omitido: %', v_target_item;
            CONTINUE;
        END;

        v_shell_cmd := FORMAT(
            'if timeout %s bash -c "echo > /dev/tcp/%s/%s" 2>/dev/null; then echo 1; else echo 0; fi',
            p_timeout,
            host(ip),
            port
        );

        TRUNCATE pg_temp.tmp_tcp_check_result;
        v_t0 := clock_timestamp();
        
        BEGIN
            EXECUTE FORMAT('COPY pg_temp.tmp_tcp_check_result FROM PROGRAM $__$ %s $__$ WITH (DELIMITER ''^'');', v_shell_cmd);
            SELECT res INTO v_success FROM pg_temp.tmp_tcp_check_result LIMIT 1;
            status_connect := (COALESCE(v_success, 0) = 1);
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Error ejecutando sonda TCP en %:% -> %', host(ip), port, SQLERRM;
            status_connect := FALSE;
        END;

        latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

        RETURN NEXT;
    END LOOP;

    DROP TABLE IF EXISTS pg_temp.tmp_tcp_check_result;
    RETURN;
END;
$$;

REVOKE ALL ON FUNCTION fdw.pg_tcpcheck(TEXT, INTEGER, INTEGER, TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.pg_tcpcheck(TEXT, INTEGER, INTEGER, TEXT) IS
'¿QUÉ HACE?: Comprueba a nivel de red (TCP) si uno o varios servidores tienen su puerto abierto y respondiendo.
¿QUÉ RETORNA?: Retorna una TABLA con 4 columnas por destino (ip, port, status_connect, latency_ms).
FUNCIONAMIENTO: Lanza una prueba de socket TCP desde el sistema operativo (/dev/tcp) contra cada IP:puerto y mide su latencia.
PARÁMETROS:
- p_targets (TEXT, obligatorio): Lista de IPs o IP:puerto separados por coma.
- p_default_port (INTEGER, default 5432): Puerto TCP por defecto si un destino en p_targets no lo especifica.
- p_timeout (INTEGER, default 2): Tiempo límite de espera en segundos (1 a 30).
- p_log_level (TEXT, default notice): Nivel de mensajes en consola (notice, warning, error, etc.).';



CREATE SCHEMA IF NOT EXISTS fdw;
CREATE SCHEMA IF NOT EXISTS psql;
CREATE SCHEMA IF NOT EXISTS mssql;

CREATE EXTENSION IF NOT EXISTS dblink        WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS tds_fdw       WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS pgcrypto      WITH SCHEMA fdw;
CREATE EXTENSION IF NOT EXISTS pg_background WITH SCHEMA fdw;



-- =========================================================================================
-- [DOMINIO 2]: TOPOLOGÍA Y RADAR
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_dbms (
    id_dbms      SERIAL PRIMARY KEY,
    name         VARCHAR(50) UNIQUE NOT NULL,
    is_supported BOOLEAN NOT NULL DEFAULT TRUE,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO fdw.cat_dbms (name, is_supported) VALUES 
    ('POSTGRESQL', TRUE),
    ('SQLSERVER',  TRUE),
    ('MYSQL',      FALSE),
    ('ORACLE',     FALSE)
ON CONFLICT (name) DO UPDATE 
SET is_supported = EXCLUDED.is_supported;


-- =========================================================================================
-- [DOMINIO 3]: BÓVEDA CERO-CONFIANZA (Credenciales)
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_logins (
    id_credential SERIAL PRIMARY KEY,
    auth_user     VARCHAR(100) NOT NULL,
    auth_password BYTEA NOT NULL, -- Cifrado con pgp_sym_encrypt(password, key, 'cipher-algo=aes256')
    description TEXT,
    is_active     BOOLEAN NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);



CREATE TABLE IF NOT EXISTS fdw.cat_servers (
    id_server      SERIAL PRIMARY KEY,
    id_dbms        INT NOT NULL REFERENCES fdw.cat_dbms(id_dbms) ON DELETE RESTRICT,
    id_credential  INT NOT NULL REFERENCES fdw.cat_logins(id_credential) ON DELETE RESTRICT,
    ip_server      INET NOT NULL,
    port           INT NOT NULL CHECK (port BETWEEN 1 AND 65535),
    default_db     VARCHAR(100) DEFAULT 'postgres',
    server_version VARCHAR(50) CHECK (server_version IS NULL OR server_version ~ '^[0-9]+(\.[0-9]+)*$'),
    environment    VARCHAR(20) DEFAULT 'PROD',
    custom_params  JSONB DEFAULT '{}'::jsonb,  --- puedes configurar parametros como max_workers
    is_active      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (ip_server, port)
);

-- =========================================================================================
-- [DOMINIO 1]: CONFIGURACIÓN GLOBAL (Corregido y Homologado)
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.config (
    id_config   SERIAL PRIMARY KEY,
    name        VARCHAR(255) UNIQUE NOT NULL,
    value       VARCHAR(255) NOT NULL,
    unit        VARCHAR(50),
    description TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO fdw.config (name, value, unit, description) VALUES 
    ('default_connection_timeout',  '3',                 'seconds',  'Tiempo global para pruebas TCP/SQL si el servidor no tiene override.'),
    ('discovery_enable_tcp_check',  'true',              'boolean',  'Usa (true) en PostgreSQL con acceso al S.O, usa (pg_tcpcheck). Usar false en PaaS (Cloud SQL, RDS).'),
    ('discovery_enable_db_probe',   'true',              'boolean',  'Usa (true) para ejecutar SELECT 1 individual por cada BD descubierta. Usar false en escala masiva (+6,000 servidores) para confiar en status=1 de cat_databases.'),
    ('global_max_workers',          '80',                'workers',  'Tope absoluto de procesos pg_background en toda la instancia.'),
    ('default_workers_per_server',  '2',                 'workers',  'Hilos por defecto para servidores sin override en custom_params.'),
    ('hard_cap_workers_per_server', '10',                'workers',  'Techo de acero por servidor. Previene acaparamiento por mala configuración.'),
    ('application_name',            'SQLMeta Tracker',   'text',     'Identificador de aplicación enviado en el connection string de dblink.'),
    ('default_statement_timeout',   '1200000',           'ms',       'Timeout de ejecución por defecto en el servidor remoto (20 min).'),
    ('default_process_timeout_sec', '1200',              'seconds',  'Timeout guardián a nivel de proceso OS pg_background (1200s = 20 min, 0 = ilimitado).'),
    ('discovery_tcp_timeout_sec',   '2',                 'seconds',  'Timeout estricto para sonda TCP en descubrimiento.'),
    ('discovery_sql_timeout_sec',   '3',                 'seconds',  'Timeout estricto para sonda SQL (version/databases) en descubrimiento.'),
    ('discovery_db_timeout_sec',    '2',                 'seconds',  'Timeout estricto para prueba SELECT 1 por base de datos en descubrimiento.'),
    ('default_lock_timeout',        '5000',              'ms',       'Timeout de bloqueos por defecto en el servidor remoto (5 seg).'),
    ('default_client_encoding',     'utf8',              'text',     'Codificación de cliente inyectada en la sesión remota.'),
    ('default_sslmode',             'prefer',            'text',     'Modo SSL por defecto para conexiones libpq (prefer/require/verify-full).'),
    ('default_fetch_batch_size',    '5000',              'rows',     'Cantidad de filas por lote cuando una query usa cursor dblink_fetch.'),
    ('default_fetch_delay_ms',      '0',                 'ms',       'Pausa en milisegundos entre cada fetch para evitar saturar el servidor remoto (0 = sin pausa).'),
    ('max_fetch_delay_ms',          '5000',              'ms',       'Techo máximo permitido de pausa entre fetches (5 seg) para evitar sesiones colgadas.'),
    ('default_part_interval',       'MONTHLY',           'enum',     'Intervalo por defecto para tablas particionadas (HOURLY, DAILY, MONTHLY).'),
    ('default_retention_period',    '3 mons',            'interval', 'Periodo de retención por defecto antes de purgar particiones históricas.'),
    ('default_pre_create_amount',   '12',                'units',    'Cantidad de particiones futuras a pre-crear automáticamente.'),
    ('user_mapping_tds_fdw',        'postgres',          'role',     'Usuario local de PostgreSQL usado en CREATE USER MAPPING FOR <user> de tds_fdw.'),
    ('version',                     '3.0',               'text',     'Versión  del proyecto'),
    ('tds_version',                 '7.4',               'text',     'Versión del framework / protocolo TDS por defecto (ej. 7.4 para SQL Server).')  
ON CONFLICT (name) DO UPDATE 
SET value = EXCLUDED.value, updated_at = clock_timestamp();




-- =========================================================================================
-- [DOMINIO 2]: CATÁLOGO DE TABLAS Y COLUMNAS DESTINO (Reutilizable y Sin Borrado en Cascada)
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_target_tables (
    id_target_table      SERIAL PRIMARY KEY,
    target_schema        VARCHAR(100) NOT NULL,
    target_table         VARCHAR(100) NOT NULL,
    is_partitioned       BOOLEAN      NOT NULL DEFAULT FALSE,
    partition_column     VARCHAR(100) NOT NULL DEFAULT 'date_insert',
    keep_latest_snapshot BOOLEAN      NOT NULL DEFAULT FALSE,
    description          TEXT,
    is_active            BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at           TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (target_schema, target_table)
);
COMMENT ON TABLE fdw.cat_target_tables IS 'Catálogo maestro de tablas destino. Múltiples queries pueden apuntar a la misma tabla.';
COMMENT ON COLUMN fdw.cat_target_tables.is_partitioned IS 'TRUE = La tabla destino (o su his_* cuando keep_latest_snapshot=TRUE) se crea como PARTITION BY RANGE en prttb.';
COMMENT ON COLUMN fdw.cat_target_tables.partition_column IS 'Columna TIMESTAMPTZ clave de particionamiento (por defecto date_insert).';
COMMENT ON COLUMN fdw.cat_target_tables.keep_latest_snapshot IS 'TRUE = Crea automáticamente <schema>.his_<tabla> (particionada prttb) para ingesta y <schema>.<tabla> (LOGGED) para la última foto vigente.';



CREATE TABLE IF NOT EXISTS fdw.cat_target_columns (
    id_column       SERIAL PRIMARY KEY,
    id_target_table INT NOT NULL REFERENCES fdw.cat_target_tables(id_target_table) ON DELETE RESTRICT,
    column_order    SMALLINT NOT NULL CHECK (column_order > 0),
    column_name     VARCHAR(100) NOT NULL,
    data_type       VARCHAR(100) NOT NULL, -- Ej. 'INT', 'VARCHAR(255)'
    created_at      TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id_target_table, column_order),
    UNIQUE (id_target_table, column_name)
);

COMMENT ON TABLE fdw.cat_target_tables IS 'Catálogo maestro de tablas destino. Múltiples queries pueden apuntar a la misma tabla.';
COMMENT ON TABLE fdw.cat_target_columns IS 'Columnas y tipos para dblink/INSERT. Borrar una fila aquí no afecta a cat_queries ni a cat_target_tables.';


-- =========================================================================================
-- [DOMINIO 4]: DICCIONARIO DINÁMICO Y DEFINICIÓN DE COLUMNAS DE RETORNO
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_queries (
    id_query             SERIAL PRIMARY KEY,
    id_dbms              INT NOT NULL REFERENCES fdw.cat_dbms(id_dbms) ON DELETE RESTRICT,
    id_target_table      INT NOT NULL REFERENCES fdw.cat_target_tables(id_target_table) ON DELETE RESTRICT,
    query_name           VARCHAR(50) NOT NULL,
    query                TEXT NOT NULL,
    lvl_exec             VARCHAR(20) NOT NULL DEFAULT 'DATABASE' CHECK (lvl_exec IN ('SERVER', 'DATABASE')),
    fetch_batch_size     INT NOT NULL DEFAULT 0 CHECK (fetch_batch_size >= 0),
    fetch_delay_ms       INT NOT NULL DEFAULT 0 CHECK (fetch_delay_ms >= 0),
    pagination_column    VARCHAR(128) NULL,
    statement_timeout_ms INT NULL,
    lock_timeout_ms      INT NULL,
    process_timeout_sec  INT NULL CHECK (process_timeout_sec >= 0), -- 0 = Ilimitado | NULL = Hereda default_process_timeout_sec (1200s)
    min_version          VARCHAR(50) NOT NULL DEFAULT '0'   CHECK (min_version ~ '^[0-9]+(\.[0-9]+)*$'),
    max_version          VARCHAR(50) NOT NULL DEFAULT '999' CHECK (max_version ~ '^[0-9]+(\.[0-9]+)*$'),
    description          TEXT,
    is_active            BOOLEAN NOT NULL DEFAULT TRUE,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),

    CONSTRAINT uq_cat_queries_dbms_name_versions UNIQUE (id_dbms, query_name, min_version, max_version)
);

COMMENT ON COLUMN fdw.cat_queries.fetch_batch_size 
IS '0 = Ejecución directa en un solo paso. > 0 = Extracción por lotes de N filas con COMMIT por cada lote.';

COMMENT ON COLUMN fdw.cat_queries.fetch_delay_ms 
IS 'Tiempo de espera en milisegundos entre cada lote fetch para no saturar el servidor remoto (0 = sin pausa, hereda default_fetch_delay_ms).';

COMMENT ON COLUMN fdw.cat_queries.pagination_column 
IS 'Opcional para SQL Server (tds_fdw): Columna incremental (ej. id o OffsetArchivo) para paginación Keyset ultra-rápida; si es NULL usa OFFSET/FETCH automático.';

COMMENT ON COLUMN fdw.cat_queries.process_timeout_sec
IS 'Timeout guardián a nivel de proceso OS pg_background en segundos (0 = ilimitado, NULL = hereda default_process_timeout_sec en fdw.config).';


-- 3. Tabla Maestra Particionada fdw.log_exec_query (Particiones en prttb)
CREATE TABLE fdw.log_exec_query (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    task_id        BIGINT       NULL,                   -- Enlace forense directo a fdw.job_tasks.task_id (NULL si es ejecución manual)
    batch_group_id BIGINT       NULL,                   -- Agrupa todos los fetches (1..N) de una misma corrida
    fetch_seq      INT          NOT NULL DEFAULT 0,     -- 0 = Directo | 1..N = Número de iteración dblink_fetch
    is_last_fetch  BOOLEAN      NOT NULL DEFAULT TRUE,  -- TRUE en ejecución directa o en el último fetch del cursor
    id_server      INT          NOT NULL,
    id_query       INT          NOT NULL,
    db_name        VARCHAR(255) NOT NULL,
    status         VARCHAR(15)  NOT NULL CHECK (status IN ('OK', 'ERROR', 'CANCELED')),
    rows_affected  BIGINT       NOT NULL DEFAULT 0,
    error_msg      TEXT,                                -- NULL si status = 'OK'
    query_exec     TEXT,                                -- NULL si status = 'OK' | Poblado solo en fallo (masked)
    start_time     TIMESTAMPTZ  NOT NULL,
    date_insert    TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp()
) PARTITION BY RANGE (date_insert);

COMMENT ON TABLE fdw.log_exec_query IS 'Bitácora interna particionada con trazabilidad granular por lote fetch (Maestra en fdw, particiones en prttb).';
COMMENT ON COLUMN fdw.log_exec_query.task_id IS 'Identificador único de tarea del orquestador (fdw.job_tasks.task_id); NULL cuando se invoca manualmente en terminal.';
COMMENT ON COLUMN fdw.log_exec_query.batch_group_id IS 'ID único de corrida que agrupa todos los lotes fetch (1..N) de un mismo cursor.';
COMMENT ON COLUMN fdw.log_exec_query.fetch_seq IS '0 = Ejecución directa (Single-Shot). >= 1 = Número secuencial de lote dblink_fetch.';
COMMENT ON COLUMN fdw.log_exec_query.is_last_fetch IS 'Indica si este registro corresponde al cierre/último lote del cursor.';

-- 4. Índices optimizados para auditoría general y rastreo de corridas por cursor
CREATE INDEX idx_log_exec_query_srv_qry_date
ON fdw.log_exec_query (id_server, id_query, date_insert DESC);

CREATE INDEX idx_log_exec_query_task_id
ON fdw.log_exec_query (task_id, id DESC)
WHERE task_id IS NOT NULL;

CREATE INDEX idx_log_exec_query_batch_group
ON fdw.log_exec_query (batch_group_id, fetch_seq)
WHERE batch_group_id IS NOT NULL;

CREATE INDEX idx_log_exec_query_failures
ON fdw.log_exec_query (status, date_insert DESC)
WHERE status <> 'OK';


-- 5. Registrar política en prttb y crear particiones
SELECT prttb.fn_register_partition_policy(
    p_target_schema     => 'fdw',
    p_target_table      => 'log_exec_query',
    p_part_interval     => COALESCE((SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'), 'MONTHLY'::prttb.partition_interval),
    p_retention_period  => COALESCE((SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'), '3 mons'::INTERVAL),
    p_pre_create_amount => COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'), 12)
);

SELECT prttb.fn_maintenance_partitions(TRUE);


-- =========================================================================================
-- [NUEVO]: TABLAS PARTICIONADAS DE SALUD Y ALCANCE (fdw.cat_server_health & fdw.cat_db_health)
-- =========================================================================================
CREATE TABLE fdw.cat_server_health (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    task_id        BIGINT        NULL,
    id_server      INT           NOT NULL,
    ip_server      INET          NOT NULL,
    port           INT           NOT NULL,
    dbms_name      VARCHAR(50)   NOT NULL,
    tcp_ok         SMALLINT      NOT NULL DEFAULT 0 CHECK (tcp_ok IN (0, 1)),
    sql_ok         SMALLINT      NOT NULL DEFAULT 0 CHECK (sql_ok IN (0, 1)),
    tcp_latency_ms NUMERIC(10,2) NULL,
    sql_latency_ms NUMERIC(10,2) NULL,
    error_msg      TEXT          NULL,
    date_insert    TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp()
) PARTITION BY RANGE (date_insert);

CREATE INDEX idx_cat_server_health_lookup
ON fdw.cat_server_health (id_server, date_insert DESC);

CREATE INDEX idx_cat_server_health_ip_lookup
ON fdw.cat_server_health (ip_server, port, date_insert DESC);

COMMENT ON TABLE fdw.cat_server_health
IS 'Bitácora particionada de alcance TCP y acceso SQL por servidor generada por fdw.sp_orchestrate_discovery.';


CREATE TABLE fdw.cat_db_health (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    task_id        BIGINT        NULL,
    id_server      INT           NOT NULL,
    ip_server      INET          NOT NULL,
    port           INT           NOT NULL,
    db_name        VARCHAR(255)  NOT NULL,
    is_reachable   SMALLINT      NOT NULL DEFAULT 0 CHECK (is_reachable IN (0, 1)),
    latency_ms     NUMERIC(10,2) NULL,
    error_msg      TEXT          NULL,
    date_insert    TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp()
) PARTITION BY RANGE (date_insert);

CREATE INDEX idx_cat_db_health_lookup
ON fdw.cat_db_health (ip_server, port, db_name, is_reachable, date_insert DESC);

COMMENT ON TABLE fdw.cat_db_health
IS 'Bitácora particionada de accesibilidad individual (SELECT 1) por base de datos generada por fdw.sp_orchestrate_discovery.';

SELECT prttb.fn_register_partition_policy(
    p_target_schema     => 'fdw',
    p_target_table      => 'cat_server_health',
    p_part_interval     => COALESCE((SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'), 'MONTHLY'::prttb.partition_interval),
    p_retention_period  => COALESCE((SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'), '3 mons'::INTERVAL),
    p_pre_create_amount => COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'), 12)
);

SELECT prttb.fn_register_partition_policy(
    p_target_schema     => 'fdw',
    p_target_table      => 'cat_db_health',
    p_part_interval     => COALESCE((SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'), 'MONTHLY'::prttb.partition_interval),
    p_retention_period  => COALESCE((SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'), '3 mons'::INTERVAL),
    p_pre_create_amount => COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'), 12)
);

SELECT prttb.fn_maintenance_partitions(TRUE);


-- =========================================================================================
-- 6. VISTA DETALLADA SOLICITADA: fdw.vw_log_exec_query (Incluye target_schema, target_table y task_id)
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_log_exec_query AS
SELECT l.id,
       l.task_id,
       l.batch_group_id,
       l.fetch_seq,
       l.is_last_fetch,
       s.ip_server,
       s.port,
       q.query_name,
       q.lvl_exec,
       t.target_schema,
       t.target_table,
       l.db_name,
       l.status,
       l.rows_affected,
       round(EXTRACT(EPOCH FROM (l.date_insert - l.start_time))::NUMERIC, 3) AS duration_sec,
       l.start_time,
       l.date_insert,
       l.error_msg,
       l.query_exec
FROM fdw.log_exec_query l
LEFT JOIN fdw.cat_servers s       ON s.id_server       = l.id_server
LEFT JOIN fdw.cat_queries q       ON q.id_query        = l.id_query
LEFT JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table;

COMMENT ON VIEW fdw.vw_log_exec_query IS 'Vista operativa de auditoría con esquema/tabla destino, duración, task_id y secuencia de lotes fetch.';


-- =========================================================================================
-- 7. VISTA RESUMEN DE EJECUCIONES FETCH: fdw.vw_log_fetch_summary (Primero vs Último Fetch)
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_log_fetch_summary AS
SELECT l.batch_group_id,
       MAX(l.task_id)                                                                          AS task_id,
       s.ip_server,
       s.port,
       q.query_name,
       t.target_schema,
       t.target_table,
       l.db_name,
       COUNT(*)                                                                                AS total_fetches,
       SUM(l.rows_affected)                                                                    AS total_rows_fetched,
       CASE
           WHEN bool_or(l.status = 'ERROR')    THEN 'ERROR'
           WHEN bool_or(l.status = 'CANCELED') THEN 'CANCELED'
           ELSE 'OK'
       END                                                                                     AS final_status,
       MIN(l.start_time) FILTER (WHERE l.fetch_seq = 1)                                        AS first_fetch_start_time,
       MAX(l.date_insert) FILTER (WHERE l.is_last_fetch = TRUE)                                AS last_fetch_end_time,
       round(EXTRACT(EPOCH FROM (MAX(l.date_insert) - MIN(l.start_time)))::NUMERIC, 3)         AS total_duration_sec,
       MAX(l.error_msg) FILTER (WHERE l.status <> 'OK')                                        AS failure_reason
FROM fdw.log_exec_query l
LEFT JOIN fdw.cat_servers s       ON s.id_server       = l.id_server
LEFT JOIN fdw.cat_queries q       ON q.id_query        = l.id_query
LEFT JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
WHERE l.batch_group_id IS NOT NULL
GROUP BY l.batch_group_id, s.ip_server, s.port, q.query_name, t.target_schema, t.target_table, l.db_name;

COMMENT ON VIEW fdw.vw_log_fetch_summary IS 'Resumen ejecutivo por corrida de cursor: muestra cuándo inició el primer fetch, cuándo terminó el último y estatus global.';
 
 


/* =========================================================================================
   NOMBRE      : fdw.fn_escape_conninfo_val
   ¿QUÉ HACE?  : Protege textos (como contraseñas o nombres de usuario con caracteres especiales)
                 para que puedan viajar dentro de una cadena de conexión de PostgreSQL (libpq)
                 sin romper la sintaxis ni causar errores de conexión.
   ¿QUÉ RETORNA?:
                 Retorna un valor escalar de tipo TEXT con el texto escapado y envuelto entre
                 comillas simples (por ejemplo: 'mi\\pass\'123').
   FUNCIONAMIENTO:
                 Duplica las barras invertidas (\) y las comillas simples (') según las reglas
                 oficiales de libpq y encierra el resultado entre comillas simples.

   PARÁMETROS  :
   - p_val (TEXT | Obligatorio):
       Texto original que se desea proteger antes de insertarlo en una cadena de conexión
       (conninfo). Si recibe NULL, la función retorna NULL automáticamente (STRICT).
========================================================================================= */
CREATE OR REPLACE FUNCTION fdw.fn_escape_conninfo_val(p_val TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
STRICT
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    -- Escapa '\' y ''' según especificación libpq y envuelve en comillas simples
    RETURN '''' || replace(replace(p_val, '\', '\\'), '''', '\''') || '''';
EXCEPTION
    WHEN QUERY_CANCELED THEN
        RAISE EXCEPTION 'CANCELED [LIBPQ_ESCAPE]: Operación cancelada durante el escapado de parámetros.';
    WHEN OTHERS THEN
        RAISE EXCEPTION 'ERROR [LIBPQ_ESCAPE]: %', SQLERRM;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_escape_conninfo_val(TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_escape_conninfo_val(TEXT) IS
'¿QUÉ HACE?: Protege textos (como contraseñas con caracteres especiales) para que puedan usarse en una cadena de conexión libpq sin romper su sintaxis.
¿QUÉ RETORNA?: Retorna un valor TEXT con el texto escapado y envuelto entre comillas simples.
FUNCIONAMIENTO: Escapa barras invertidas (\) y comillas simples ('') y encierra el resultado entre comillas simples.
PARÁMETROS:
- p_val (TEXT, obligatorio): Texto original a escapar para la cadena de conexión.';



/* =========================================================================================
   NOMBRE      : fdw.pg_tcpcheck
   ¿QUÉ HACE?  : Comprueba a nivel de red (TCP) si uno o varios servidores remotos tienen su
                 puerto abierto y están respondiendo antes de intentar conectarse por SQL.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA con 4 columnas por cada servidor evaluado:
                 • ip (INET): Dirección IP del servidor probado.
                 • port (INTEGER): Puerto TCP evaluado.
                 • status_connect (BOOLEAN): TRUE si el puerto respondió, FALSE si falló o agotó tiempo.
                 • latency_ms (NUMERIC): Tiempo de respuesta de red en milisegundos.
   FUNCIONAMIENTO:
                 Ejecuta una prueba rápida de socket TCP desde el sistema operativo (/dev/tcp)
                 contra cada dirección IP y puerto indicado dentro de la lista, respetando el
                 tiempo máximo de espera configurado.

   PARÁMETROS  :
   - p_targets (TEXT | Obligatorio):
       Lista de servidores a probar separados por coma (ej. '10.0.0.1:5432,10.0.0.2:1433').
       Si algún servidor no incluye puerto, usará el valor de p_default_port.

   - p_default_port (INTEGER | Default: 5432):
       Puerto TCP que se usará por defecto para los destinos que no especifiquen puerto en p_targets.

   - p_timeout (INTEGER | Default: 2):
       Tiempo máximo en segundos que esperará la prueba antes de dar el puerto por cerrado
       o inalcanzable (rango permitido: 1 a 30 segundos).

   - p_log_level (TEXT | Default: 'notice'):
       Nivel de mensajes en consola durante la prueba ('debug5'..'debug1', 'log', 'notice',
       'warning' o 'error'). Usa 'error' cuando se invoca desde procesos silenciosos.
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.pg_tcpcheck(
    p_targets      TEXT,
    p_default_port INTEGER DEFAULT 5432,
    p_timeout      INTEGER DEFAULT 2,
    p_log_level    TEXT    DEFAULT 'notice'
)
RETURNS TABLE (
    ip             INET,
    port           INTEGER,
    status_connect BOOLEAN,
    latency_ms     NUMERIC(10,2)
)
LANGUAGE plpgsql
SET search_path = pg_temp, fdw, pg_catalog
SECURITY DEFINER
AS $$
DECLARE
    v_target_item TEXT;
    v_raw_host    TEXT;
    v_raw_port    TEXT;
    v_shell_cmd   TEXT;
    v_success     INTEGER;
    v_t0          TIMESTAMPTZ;
BEGIN
    -- 1. Validar nivel de log permitido y timeout seguro
    IF LOWER(p_log_level) NOT IN ('debug5', 'debug4', 'debug3', 'debug2', 'debug1', 'log', 'notice', 'warning', 'error') THEN
        RAISE EXCEPTION 'Nivel de log "%" no válido. Use: debug5..1, log, notice, warning o error.', p_log_level;
    END IF;

    IF p_timeout IS NULL OR p_timeout < 1 OR p_timeout > 30 THEN
        RAISE EXCEPTION 'Timeout TCP inválido (%). Debe estar entre 1 y 30 segundos.', p_timeout;
    END IF;

    -- 2. Aplicar configuración de log localmente para esta función
    PERFORM pg_catalog.set_config('client_min_messages', LOWER(p_log_level), true);

    -- 3. Crear tabla temporal en pg_temp (Silenciamos cualquier aviso de creación con 'error')
    PERFORM pg_catalog.set_config('client_min_messages', 'error', true);
    DROP TABLE IF EXISTS pg_temp.tmp_tcp_check_result;
    CREATE TEMP TABLE pg_temp.tmp_tcp_check_result (res INTEGER);
    PERFORM pg_catalog.set_config('client_min_messages', LOWER(p_log_level), true);

    -- 4. Procesar targets
    FOR v_target_item IN 
        SELECT unnest(string_to_array(replace(p_targets, ' ', ''), ','))
    LOOP
        v_raw_host := NULL;
        v_raw_port := NULL;

        IF v_target_item ~ ':' THEN
            v_raw_host := split_part(v_target_item, ':', 1);
            v_raw_port := split_part(v_target_item, ':', 2);
        ELSE
            v_raw_host := v_target_item;
            v_raw_port := p_default_port::TEXT;
        END IF;

        -- Validación estricta de IP/Puerto (previene inyección en bash)
        BEGIN
            ip   := v_raw_host::INET;
            port := v_raw_port::INTEGER;
            IF port < 1 OR port > 65535 THEN
                RAISE EXCEPTION 'Puerto fuera de rango';
            END IF;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Formato inválido omitido: %', v_target_item;
            CONTINUE;
        END;

        v_shell_cmd := FORMAT(
            'if timeout %s bash -c "echo > /dev/tcp/%s/%s" 2>/dev/null; then echo 1; else echo 0; fi',
            p_timeout,
            host(ip),
            port
        );

        TRUNCATE pg_temp.tmp_tcp_check_result;
        v_t0 := clock_timestamp();
        
        BEGIN
            EXECUTE FORMAT('COPY pg_temp.tmp_tcp_check_result FROM PROGRAM $__$ %s $__$ WITH (DELIMITER ''^'');', v_shell_cmd);
            SELECT res INTO v_success FROM pg_temp.tmp_tcp_check_result LIMIT 1;
            status_connect := (COALESCE(v_success, 0) = 1);
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Error ejecutando sonda TCP en %:% -> %', host(ip), port, SQLERRM;
            status_connect := FALSE;
        END;

        latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

        RETURN NEXT;
    END LOOP;

    DROP TABLE IF EXISTS pg_temp.tmp_tcp_check_result;
    RETURN;
END;
$$;

REVOKE ALL ON FUNCTION fdw.pg_tcpcheck(TEXT, INTEGER, INTEGER, TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.pg_tcpcheck(TEXT, INTEGER, INTEGER, TEXT) IS
'¿QUÉ HACE?: Comprueba a nivel de red (TCP) si uno o varios servidores tienen su puerto abierto y respondiendo.
¿QUÉ RETORNA?: Retorna una TABLA con 4 columnas por destino (ip, port, status_connect, latency_ms).
FUNCIONAMIENTO: Lanza una prueba de socket TCP desde el sistema operativo (/dev/tcp) contra cada IP:puerto y mide su latencia.
PARÁMETROS:
- p_targets (TEXT, obligatorio): Lista de IPs o IP:puerto separados por coma.
- p_default_port (INTEGER, default 5432): Puerto TCP por defecto si un destino en p_targets no lo especifica.
- p_timeout (INTEGER, default 2): Tiempo límite de espera en segundos (1 a 30).
- p_log_level (TEXT, default notice): Nivel de mensajes en consola (notice, warning, error, etc.).';






/* =========================================================================================
   NOMBRE      : fdw.fn_provision_target_table
   ¿QUÉ HACE?  : Crea físicamente en PostgreSQL la tabla destino donde se guardarán los datos
                 recolectados, configurando automáticamente su particionamiento mensual/diario
                 (en el esquema prttb) y su tabla de fotografía vigente si aplica.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA de 1 fila con 4 columnas de resultado:
                 • status (SMALLINT): 1 = Éxito, 0 = Error, -1 = Cancelado.
                 • is_partitioned (BOOLEAN): TRUE si la tabla quedó particionada, FALSE si es normal.
                 • ddl_executed (TEXT): Código SQL (CREATE SCHEMA / CREATE TABLE) que se ejecutó.
                 • message (TEXT): Mensaje descriptivo del resultado de la creación.
   FUNCIONAMIENTO:
                 Lee la definición de columnas en fdw.cat_target_columns, crea el esquema y la
                 tabla física (o his_<tabla> si keep_latest_snapshot = TRUE), registra la política
                 en prttb, pre-crea las particiones futuras y crea la tabla vigente con su índice.

   PARÁMETROS  :
   - p_id_target_table (INT | Default: NULL):
       ID de la tabla en fdw.cat_target_tables. Si es NULL, debes indicar p_target_schema y
       p_target_table.

   - p_target_schema (VARCHAR | Default: NULL):
       Nombre del esquema destino (ej. 'mssql' o 'psql') cuando no se pasa p_id_target_table.

   - p_target_table (VARCHAR | Default: NULL):
       Nombre de la tabla destino cuando no se pasa p_id_target_table.

   - p_is_partitioned (BOOLEAN | Default: NULL):
       Permite forzar si la tabla será particionada o no.
       • NULL = Usa el valor guardado en fdw.cat_target_tables.is_partitioned.
       • TRUE / FALSE = Sobrescribe y actualiza la configuración de particionamiento.

   - p_part_interval (prttb.partition_interval | Default: NULL):
       Frecuencia de las particiones ('DAILY', 'MONTHLY', 'YEARLY').
       • NULL = Toma el valor configurado en fdw.config (default_part_interval).

   - p_retention_period (INTERVAL | Default: NULL):
       Tiempo que se conservarán las particiones históricas antes de purgarlas (ej. '3 mons').
       • NULL = Toma el valor configurado en fdw.config (default_retention_period).

   - p_pre_create_amount (INT | Default: NULL):
       Cantidad de particiones futuras que se dejarán creadas por adelantado.
       • NULL = Toma el valor configurado en fdw.config (default_pre_create_amount).

   - p_verbose (BOOLEAN | Default: FALSE):
       Reservado para modo detallado durante el aprovisionamiento.
========================================================================================= */


CREATE OR REPLACE FUNCTION fdw.fn_provision_target_table(
    p_id_target_table   INT                      DEFAULT NULL,
    p_target_schema     VARCHAR                  DEFAULT NULL,
    p_target_table      VARCHAR                  DEFAULT NULL,
    p_is_partitioned    BOOLEAN                  DEFAULT NULL,
    p_part_interval     prttb.partition_interval DEFAULT NULL,
    p_retention_period  INTERVAL                 DEFAULT NULL,
    p_pre_create_amount INT                      DEFAULT NULL,
    p_verbose           BOOLEAN                  DEFAULT FALSE
)
RETURNS TABLE(
    status          SMALLINT,
    is_partitioned  BOOLEAN,
    ddl_executed    TEXT,
    message         TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, prttb, pg_catalog, pg_temp
AS $$
DECLARE
    v_tbl                   RECORD;
    v_cols_ddl              TEXT;
    v_has_date_insert_col   BOOLEAN := FALSE;
    v_effective_is_part     BOOLEAN;
    v_part_col              TEXT;
    v_ingest_table          TEXT;

    v_eff_interval          prttb.partition_interval;
    v_eff_retention         INTERVAL;
    v_eff_pre_create        INT;

    v_phys_exists           BOOLEAN;
    v_phys_is_partitioned   BOOLEAN;
    v_lat_exists            BOOLEAN;
    v_part_start            TIMESTAMPTZ;
    v_part_end              TIMESTAMPTZ;
    v_part_step             INTERVAL;
    v_part_fmt              TEXT;
    v_part_name             TEXT;

    v_create_schema_sql     TEXT;
    v_create_table_sql      TEXT;
    v_create_latest_sql     TEXT;
    v_policy_msg            TEXT := '';
    v_full_ddl_log          TEXT := '';
BEGIN
    IF p_id_target_table IS NULL AND (NULLIF(trim(p_target_schema), '') IS NULL OR NULLIF(trim(p_target_table), '') IS NULL) THEN
        RETURN QUERY SELECT 0::SMALLINT, NULL::BOOLEAN, NULL::TEXT,
            'CRITICAL [VALIDACIÓN]: Debe proporcionar p_id_target_table o la pareja (p_target_schema, p_target_table).'::TEXT;
        RETURN;
    END IF;

    SELECT t.id_target_table, t.target_schema, t.target_table,
           t.is_partitioned, t.partition_column, t.keep_latest_snapshot, t.is_active
    INTO v_tbl
    FROM fdw.cat_target_tables t
    WHERE (p_id_target_table IS NOT NULL AND t.id_target_table = p_id_target_table)
       OR (p_id_target_table IS NULL AND t.target_schema = trim(p_target_schema) AND t.target_table = trim(p_target_table))
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 0::SMALLINT, NULL::BOOLEAN, NULL::TEXT,
            format('CRITICAL [CATÁLOGO]: La tabla destino no está registrada en fdw.cat_target_tables (id=%s, %s.%s).',
                   COALESCE(p_id_target_table::TEXT, 'NULL'), COALESCE(p_target_schema, 'NULL'), COALESCE(p_target_table, 'NULL'));
        RETURN;
    END IF;

    IF NOT v_tbl.is_active THEN
        RETURN QUERY SELECT 0::SMALLINT, v_tbl.is_partitioned, NULL::TEXT,
            format('CRITICAL [CATÁLOGO]: La tabla destino %I.%I (id=%s) está marcada como inactiva.',
                   v_tbl.target_schema, v_tbl.target_table, v_tbl.id_target_table);
        RETURN;
    END IF;

    v_effective_is_part := COALESCE(p_is_partitioned, v_tbl.is_partitioned);
    v_part_col          := COALESCE(NULLIF(trim(v_tbl.partition_column), ''), 'date_insert');
    v_ingest_table      := CASE WHEN v_tbl.keep_latest_snapshot THEN 'his_' || v_tbl.target_table ELSE v_tbl.target_table END;

    IF p_is_partitioned IS NOT NULL AND p_is_partitioned IS DISTINCT FROM v_tbl.is_partitioned THEN
        UPDATE fdw.cat_target_tables
        SET is_partitioned = p_is_partitioned
        WHERE id_target_table = v_tbl.id_target_table;
    END IF;

    SELECT string_agg(format('    %I %s', c.column_name, c.data_type), E',\n' ORDER BY c.column_order),
           bool_or(lower(c.column_name) = 'date_insert')
    INTO v_cols_ddl, v_has_date_insert_col
    FROM fdw.cat_target_columns c
    WHERE c.id_target_table = v_tbl.id_target_table;

    IF v_cols_ddl IS NULL THEN
        RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, NULL::TEXT,
            format('CRITICAL [METADATOS]: La tabla %I.%I (id=%s) no tiene columnas definidas en fdw.cat_target_columns.',
                   v_tbl.target_schema, v_tbl.target_table, v_tbl.id_target_table);
        RETURN;
    END IF;

    IF lower(v_tbl.target_schema) IN ('pg_catalog', 'information_schema', 'pg_toast') THEN
        RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, NULL::TEXT,
            format('CRITICAL [SEGURIDAD]: Esquema destino prohibido: %I.', v_tbl.target_schema);
        RETURN;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = v_tbl.target_schema
          AND c.relname = v_ingest_table
          AND c.relkind IN ('r', 'p')
    ),
    EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_partitioned_table pt ON pt.partrelid = c.oid
        WHERE n.nspname = v_tbl.target_schema
          AND c.relname = v_ingest_table
    )
    INTO v_phys_exists, v_phys_is_partitioned;

    IF v_phys_exists THEN
        IF v_phys_is_partitioned <> v_effective_is_part THEN
            v_effective_is_part := v_phys_is_partitioned;
            UPDATE fdw.cat_target_tables
            SET is_partitioned = v_phys_is_partitioned
            WHERE id_target_table = v_tbl.id_target_table;
        END IF;

        v_full_ddl_log := format('-- [INFO] La tabla de ingesta %I.%I ya existe físicamente (Particionada: %s).',
                                 v_tbl.target_schema, v_ingest_table, v_effective_is_part);
    ELSE
        v_create_schema_sql := format('CREATE SCHEMA IF NOT EXISTS %I;', v_tbl.target_schema);
        EXECUTE v_create_schema_sql;
        v_full_ddl_log := v_create_schema_sql || E'\n\n';

        v_create_table_sql := format(
E'CREATE TABLE %I.%I (\n' ||
E'    id        BIGINT GENERATED ALWAYS AS IDENTITY,\n' ||
E'    ip_server INET NOT NULL,\n' ||
E'    port      INT  NOT NULL,\n' ||
E'%s%s\n' ||
E')%s;',
            v_tbl.target_schema,
            v_ingest_table,
            v_cols_ddl,
            CASE WHEN NOT v_has_date_insert_col
                 THEN E',\n    date_insert TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()'
                 ELSE ''
            END,
            CASE WHEN v_effective_is_part
                 THEN format(E'\nPARTITION BY RANGE (%I)', v_part_col)
                 ELSE ''
            END
        );

        EXECUTE v_create_table_sql;
        v_full_ddl_log := v_full_ddl_log || v_create_table_sql;
    END IF;

    IF v_effective_is_part THEN
        SELECT COALESCE(
            p_part_interval,
            (SELECT part_interval FROM prttb.ctl_partition_policy WHERE target_schema = v_tbl.target_schema AND target_table = v_ingest_table),
            (SELECT value::prttb.partition_interval FROM fdw.config WHERE name = 'default_part_interval'),
            'MONTHLY'::prttb.partition_interval
        ) INTO v_eff_interval;

        SELECT COALESCE(
            p_retention_period,
            (SELECT retention_period FROM prttb.ctl_partition_policy WHERE target_schema = v_tbl.target_schema AND target_table = v_ingest_table),
            (SELECT value::INTERVAL FROM fdw.config WHERE name = 'default_retention_period'),
            '3 mons'::INTERVAL
        ) INTO v_eff_retention;

        SELECT COALESCE(
            p_pre_create_amount,
            (SELECT pre_create_amount FROM prttb.ctl_partition_policy WHERE target_schema = v_tbl.target_schema AND target_table = v_ingest_table),
            (SELECT value::INT FROM fdw.config WHERE name = 'default_pre_create_amount'),
            12
        ) INTO v_eff_pre_create;

        IF v_eff_pre_create < 0 THEN
            RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, v_full_ddl_log,
                'CRITICAL [VALIDACIÓN]: p_pre_create_amount no puede ser negativo.'::TEXT;
            RETURN;
        END IF;

        v_policy_msg := prttb.fn_register_partition_policy(
            p_target_schema     => v_tbl.target_schema,
            p_target_table      => v_ingest_table,
            p_part_interval     => v_eff_interval,
            p_retention_period  => v_eff_retention,
            p_pre_create_amount => v_eff_pre_create
        );

        -- Crear particiones hijas directamente bajo estándar homologado: prttb.<target_schema>_<ingest_table>_<periodo>
        IF v_eff_interval::TEXT = 'DAILY' THEN
            v_part_start := date_trunc('day', CURRENT_DATE);
            v_part_step  := INTERVAL '1 day';
            v_part_fmt   := 'YYYY_MM_DD';
        ELSIF v_eff_interval::TEXT = 'YEARLY' THEN
            v_part_start := date_trunc('year', CURRENT_DATE);
            v_part_step  := INTERVAL '1 year';
            v_part_fmt   := 'YYYY';
        ELSE
            v_part_start := date_trunc('month', CURRENT_DATE);
            v_part_step  := INTERVAL '1 month';
            v_part_fmt   := 'YYYY_MM';
        END IF;

        FOR idx IN 0..GREATEST(v_eff_pre_create, 1) LOOP
            v_part_end  := v_part_start + v_part_step;
            v_part_name := left(v_tbl.target_schema || '_' || v_ingest_table || '_' || to_char(v_part_start, v_part_fmt), 63);
            IF to_regclass('prttb.' || v_part_name) IS NULL THEN
                EXECUTE format(
                    'CREATE TABLE prttb.%I PARTITION OF %I.%I FOR VALUES FROM (%L) TO (%L);',
                    v_part_name, v_tbl.target_schema, v_ingest_table, v_part_start, v_part_end
                );
            END IF;
            v_part_start := v_part_end;
        END LOOP;

        v_full_ddl_log := v_full_ddl_log || E'\n\n-- [PRTTB POLICY]: ' || v_policy_msg ||
                          format(' (Interval: %s | Retention: %s | Pre-Create: %s | Partitions: prttb.%s_%s_*)',
                                 v_eff_interval, v_eff_retention, v_eff_pre_create, v_tbl.target_schema, v_ingest_table);
    END IF;

    IF v_tbl.keep_latest_snapshot THEN
        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = v_tbl.target_schema
              AND c.relname = v_tbl.target_table
              AND c.relkind IN ('r', 'p')
        ) INTO v_lat_exists;

        IF NOT v_lat_exists THEN
            EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I;', v_tbl.target_schema);

            v_create_latest_sql := format(
E'CREATE TABLE %I.%I (\n' ||
E'    id        BIGINT GENERATED ALWAYS AS IDENTITY,\n' ||
E'    ip_server INET NOT NULL,\n' ||
E'    port      INT  NOT NULL,\n' ||
E'%s%s\n' ||
E');\n' ||
E'CREATE INDEX %I ON %I.%I (ip_server, port);',
                v_tbl.target_schema,
                v_tbl.target_table,
                v_cols_ddl,
                CASE WHEN NOT v_has_date_insert_col
                     THEN E',\n    date_insert TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()'
                     ELSE ''
                END,
                left('idx_' || v_tbl.target_schema || '_' || v_tbl.target_table || '_srv', 63),
                v_tbl.target_schema,
                v_tbl.target_table
            );

            EXECUTE v_create_latest_sql;
            v_full_ddl_log := v_full_ddl_log || E'\n\n-- [CURRENT SNAPSHOT TABLE]:\n' || v_create_latest_sql;
        ELSE
            v_full_ddl_log := v_full_ddl_log || format(E'\n\n-- [INFO] La tabla vigente %I.%I ya existe físicamente.',
                                                       v_tbl.target_schema, v_tbl.target_table);
        END IF;
    END IF;

    RETURN QUERY SELECT
        1::SMALLINT,
        v_effective_is_part,
        v_full_ddl_log,
        format('SUCCESS: Aprovisionado %I.%I (Snapshot Vigente: %s).',
               v_tbl.target_schema, v_ingest_table, v_tbl.keep_latest_snapshot);

EXCEPTION
    WHEN QUERY_CANCELED THEN
        RETURN QUERY SELECT (-1)::SMALLINT, v_effective_is_part, v_full_ddl_log,
            format('CANCELED [PROVISION_TABLE]: %s', SQLERRM);
    WHEN OTHERS THEN
        RETURN QUERY SELECT 0::SMALLINT, v_effective_is_part, v_full_ddl_log,
            format('ERROR [PROVISION_TABLE]: %s', SQLERRM);
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_provision_target_table(INT, VARCHAR, VARCHAR, BOOLEAN, prttb.partition_interval, INTERVAL, INT, BOOLEAN) FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_provision_target_table(INT, VARCHAR, VARCHAR, BOOLEAN, prttb.partition_interval, INTERVAL, INT, BOOLEAN) IS
'¿QUÉ HACE?: Crea físicamente la tabla destino (histórica particionada en prttb y/o tabla de foto vigente) a partir de su definición en el catálogo.
¿QUÉ RETORNA?: Retorna una TABLA de 1 fila con 4 columnas (status, is_partitioned, ddl_executed, message).
FUNCIONAMIENTO: Construye el DDL desde cat_target_tables y cat_target_columns, registra la política en prttb y pre-crea las particiones futuras.
PARÁMETROS:
- p_id_target_table (INT, default NULL): ID en fdw.cat_target_tables (opcional si se pasa esquema y tabla).
- p_target_schema (VARCHAR, default NULL): Nombre del esquema destino (ej. mssql, psql).
- p_target_table (VARCHAR, default NULL): Nombre de la tabla destino.
- p_is_partitioned (BOOLEAN, default NULL): NULL = Usa lo definido en cat_target_tables | TRUE/FALSE = Fuerza particionamiento.
- p_part_interval (prttb.partition_interval, default NULL): Intervalo de partición (DAILY, MONTHLY, YEARLY); NULL usa fdw.config.
- p_retention_period (INTERVAL, default NULL): Tiempo de retención (ej. 3 mons); NULL usa fdw.config.
- p_pre_create_amount (INT, default NULL): Particiones futuras a pre-crear; NULL usa fdw.config.
- p_verbose (BOOLEAN, default FALSE): Modo detallado.';





/* =========================================================================================
   NOMBRE      : fdw.fn_convert_versions
   ¿QUÉ HACE?  : Convierte una versión de texto de PostgreSQL o SQL Server (ej. '15.0.4510.2'
                 o '17.4') en un número entero grande (BIGINT) para poder comparar fácilmente
                 si la versión de un servidor es mayor o menor que otra.
   ¿QUÉ RETORNA?:
                 Retorna un número escalar de tipo BIGINT normalizado (por ejemplo: '15.0.4510.2'
                 en MSSQL se convierte a 15000004510002).
   FUNCIONAMIENTO:
                 Separa los segmentos numéricos de la versión por puntos (.) y rellena cada
                 segmento con ceros a la izquierda con ancho fijo según el motor ('PSQL' o 'MSSQL').

   PARÁMETROS  :
   - p_rdbms (TEXT | Obligatorio):
       Código del motor de base de datos. Valores permitidos: 'PSQL', 'psql', 'MSSQL' o 'mssql'.

   - p_version (TEXT | Default: '0'):
       Cadena numérica de versión a convertir (ej. '16.2', '15.0.2000.5'). Solo acepta números
       y puntos.
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.fn_convert_versions(
    p_rdbms   TEXT,
    p_version TEXT DEFAULT '0'
)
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
    IF p_rdbms NOT IN ('PSQL', 'psql', 'MSSQL', 'mssql') OR p_rdbms IS NULL THEN
        RAISE EXCEPTION 'Favor de colocar el RDBMS validos , Ejemplos: (PSQL,MSSQL)';
    END IF;

    IF v_version !~ '^[0-9.]+$' THEN
        RAISE EXCEPTION 'Valor ingresado invalido (%), solo numeros enteros o con decimales', v_version;
    END IF;

    IF p_rdbms IN ('PSQL', 'psql') THEN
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
    ELSIF p_rdbms IN ('MSSQL', 'mssql') THEN
        SELECT (
            coalesce(NULLIF(split_part(v_version, '.'::text, 1), ''), '0')
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 2), ''), '0'), 3, '0'::text)
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 3), ''), '0'), 6, '0'::text)
            || lpad(coalesce(NULLIF(split_part(v_version, '.'::text, 4), ''), '0'), 3, '0'::text)
        )
        INTO v_version_int;
    END IF;

    RETURN v_version_int;
END;
$$;

REVOKE EXECUTE ON FUNCTION fdw.fn_convert_versions(TEXT, TEXT) FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_convert_versions(TEXT, TEXT) IS
'¿QUÉ HACE?: Convierte una versión en texto de PostgreSQL o SQL Server en un número entero (BIGINT) comparable.
¿QUÉ RETORNA?: Retorna un valor numérico BIGINT con la versión normalizada.
FUNCIONAMIENTO: Divide la versión por puntos y rellena cada segmento con ceros a la izquierda según las reglas de PSQL o MSSQL.
PARÁMETROS:
- p_rdbms (TEXT, obligatorio): Motor de base de datos (PSQL o MSSQL).
- p_version (TEXT, default 0): Texto de la versión a normalizar (ej. 16.4 o 15.0.4510.2).';

-- select fdw.fn_convert_versions('PSQL','1');
-- select fdw.fn_convert_versions('MSSQL','1');


 


/* =========================================================================================
   NOMBRE      : fdw.sp_execute_remote_query
   ¿QUÉ HACE?  : Ejecuta una consulta registrada en el catálogo contra un servidor remoto
                 (PostgreSQL o SQL Server) e inserta los resultados obtenidos directamente
                 en su tabla destino local, registrando todo en la bitácora de auditoría.
   ¿QUÉ RETORNA?:
                 No retorna tabla ni valor (es un PROCEDIMIENTO). Guarda los datos en la tabla
                 destino, registra cada ejecución/lote en fdw.log_exec_query y muestra mensajes
                 de avance en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Valida servidor, credencial, versión y base de datos; descifra la contraseña en
                 memoria RAM; se conecta vía dblink (PostgreSQL) o tds_fdw (SQL Server) en modo
                 directo o paginado por lotes con COMMIT por lote, y limpia los objetos temporales.

   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor destino en fdw.cat_servers.

   - p_id_query (INT | Obligatorio):
       ID de la consulta a ejecutar en fdw.cat_queries.

   - p_db_name (VARCHAR | Default: NULL):
       Nombre de la base de datos donde correrá la consulta.
       • NULL = Usa la base de datos por defecto del servidor (cat_servers.default_db) o
                cuando la query es de nivel SERVER.
       • '<nombre_bd>' = Ejecuta la consulta en esa base de datos específica (para queries
                         de nivel DATABASE).

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra para descifrar la contraseña del servidor.
       • NULL = Lee automáticamente la variable de sesión SET fdw.vault_key.

   - p_verbose (BOOLEAN | Default: FALSE):
       Controla los mensajes en pantalla.
       • TRUE  = Imprime paso a paso el avance, lotes y errores mediante RAISE NOTICE.
       • FALSE = Ejecución silenciosa (usado por los workers en segundo plano).

   - p_task_id (BIGINT | Default: NULL):
       ID de tarea asignado por el orquestador (fdw.job_tasks.task_id) para enlazar los logs.
       • NULL = Se deja en NULL cuando ejecutas el procedimiento manualmente en consola.
========================================================================================= */

CREATE OR REPLACE PROCEDURE fdw.sp_execute_remote_query(
    IN p_id_server INT,
    IN p_id_query  INT,
    IN p_db_name   VARCHAR DEFAULT NULL,   -- NULL = usa default_db (ej. postgres / master)
    IN p_vault_key TEXT    DEFAULT NULL,   -- Si es NULL lee current_setting('fdw.vault_key', true)
    IN p_verbose   BOOLEAN DEFAULT FALSE,  -- TRUE = Imprime progreso detallado en terminal vía RAISE NOTICE
    IN p_task_id   BIGINT  DEFAULT NULL    -- ID único de tarea del orquestador (NULL en ejecución manual)
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv               RECORD;
    v_qry               RECORD;
    v_db_name           TEXT;
    v_ingest_table      TEXT;

    -- Configuración global y válvulas de control
    v_app_name          TEXT;
    v_conn_timeout      INT;
    v_stmt_timeout      INT;
    v_lock_timeout      INT;
    v_client_encoding   TEXT;
    v_sslmode           TEXT;
    v_user_mapping      TEXT;
    v_tds_version       TEXT;
    v_eff_delay_ms      INT;
    v_max_delay_ms      INT;

    -- Bóveda Zero-Trust (solo en RAM local)
    v_vault_key         TEXT;
    v_plain_password    TEXT;

    -- Identificadores de corrida sin secuencias externas
    v_batch_group_id    BIGINT;
    v_fetch_seq         INT := 0;
    v_rows_batch        BIGINT := 0;
    v_total_rows_term   BIGINT := 0;
    v_is_last           BOOLEAN := FALSE;
    v_batch_start       TIMESTAMPTZ;
    v_err_msg           TEXT;

    -- Normalización de versiones con fdw.fn_convert_versions
    v_rdbms_code        TEXT;
    v_srv_ver_big       BIGINT;
    v_min_ver_big       BIGINT;
    v_max_ver_big       BIGINT;
    v_srv_major_num     NUMERIC(6,2);

    -- Metadatos dinámicos de columnas
    v_insert_cols       TEXT;
    v_typed_cols_def    TEXT;
    v_clean_query       TEXT;
    v_debug_sql         TEXT;
    v_exec_sql          TEXT;

    -- Variables específicas PostgreSQL (dblink)
    v_conninfo          TEXT;
    v_conninfo_masked   TEXT;
    v_remote_header     TEXT;
    v_conn_name         TEXT;
    v_cursor_name       TEXT;

    -- Variables específicas SQL Server (tds_fdw)
    v_srv_md5           TEXT;
    v_ftbl_md5          TEXT;
    v_page_query        TEXT;
    v_offset_rows       BIGINT := 0;
    v_last_key_val      TEXT   := NULL;
    v_next_key_val      TEXT   := NULL;
    v_has_keyset        BOOLEAN := FALSE;
BEGIN
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);

    IF p_verbose THEN
        RAISE NOTICE '[VANGUARD] Iniciando ejecución -> id_server=% | id_query=% | db_override=% | task_id=%',
            p_id_server, p_id_query, COALESCE(p_db_name, '<DEFAULT>'), COALESCE(p_task_id::TEXT, 'MANUAL');
    END IF;

    -- 1. Validar Servidor, DBMS y Credencial
    SELECT s.id_server, s.ip_server, host(s.ip_server) AS ip_text, s.port,
           COALESCE(NULLIF(trim(s.default_db), ''), CASE WHEN upper(d.name) = 'SQLSERVER' THEN 'master' ELSE 'postgres' END) AS default_db,
           COALESCE(
               (SELECT substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)')
                FROM fdw.cat_versions v
                WHERE v.ip_server = s.ip_server
                  AND v.port      = s.port
                ORDER BY v.date_insert DESC LIMIT 1),
               NULLIF(substring(s.server_version FROM '([0-9]+(?:\.[0-9]+)*)'), ''),
               CASE WHEN upper(d.name) = 'SQLSERVER' THEN '15.0' ELSE '10.0' END
           ) AS server_version_raw,
           s.custom_params, upper(d.name) AS dbms_name, d.is_supported,
           l.id_credential, l.auth_user, l.auth_password, l.is_active AS cred_active
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
    JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
    WHERE s.id_server = p_id_server
      AND s.is_active = TRUE;

    IF NOT FOUND THEN
        RAISE WARNING 'CRITICAL [TOPOLOGÍA]: El servidor id_server=% no existe o está inactivo.', p_id_server;
        RETURN;
    END IF;

    IF NOT v_srv.cred_active THEN
        RAISE WARNING 'CRITICAL [BÓVEDA]: La credencial id_credential=% está inactiva.', v_srv.id_credential;
        RETURN;
    END IF;

    IF NOT v_srv.is_supported OR v_srv.dbms_name NOT IN ('POSTGRESQL', 'SQLSERVER') THEN
        RAISE WARNING 'CRITICAL [DBMS]: Motor % no soportado o deshabilitado.', v_srv.dbms_name;
        RETURN;
    END IF;

    -- 2. Validar Query y Tabla Destino
    SELECT q.id_query, q.query_name, q.query, q.id_target_table,
           t.target_schema, t.target_table, t.keep_latest_snapshot,
           q.lvl_exec,
           COALESCE(q.fetch_batch_size, 0) AS fetch_batch_size,
           COALESCE(q.fetch_delay_ms, 0)   AS fetch_delay_ms,
           NULLIF(trim(q.pagination_column), '') AS pagination_column,
           q.statement_timeout_ms, q.lock_timeout_ms,
           q.min_version, q.max_version,
           upper(d.name) AS dbms_name
    INTO v_qry
    FROM fdw.cat_queries q
    JOIN fdw.cat_dbms d          ON d.id_dbms         = q.id_dbms
    JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
    WHERE q.id_query  = p_id_query
      AND q.is_active = TRUE
      AND t.is_active = TRUE;

    IF NOT FOUND THEN
        RAISE WARNING 'CRITICAL [CATÁLOGO]: La query id_query=% o su tabla destino no existen o están inactivas.', p_id_query;
        RETURN;
    END IF;

    IF v_qry.dbms_name <> v_srv.dbms_name THEN
        RAISE WARNING 'CRITICAL [DBMS]: La query % (%) no coincide con el motor del servidor (%).', p_id_query, v_qry.dbms_name, v_srv.dbms_name;
        RETURN;
    END IF;

    v_ingest_table := CASE WHEN v_qry.keep_latest_snapshot THEN 'his_' || v_qry.target_table ELSE v_qry.target_table END;

    -- Validación de compatibilidad de versiones usando fdw.fn_convert_versions
    v_rdbms_code    := CASE WHEN v_srv.dbms_name = 'SQLSERVER' THEN 'MSSQL' ELSE 'PSQL' END;
    v_srv_ver_big   := fdw.fn_convert_versions(v_rdbms_code, v_srv.server_version_raw);
    v_min_ver_big   := fdw.fn_convert_versions(v_rdbms_code, v_qry.min_version);
    v_max_ver_big   := fdw.fn_convert_versions(v_rdbms_code, v_qry.max_version);
    v_srv_major_num := COALESCE(substring(v_srv.server_version_raw FROM '^([0-9]+(?:\.[0-9]+)?)'), '10.00')::NUMERIC(6,2);

    IF v_qry.query_name NOT IN ('cat_versions', 'cat_databases')
       AND (v_srv_ver_big < v_min_ver_big OR v_srv_ver_big > v_max_ver_big) THEN
        RAISE WARNING 'CRITICAL [VERSIÓN]: La query "%" requiere [% - %] (norm: % - %), servidor % tiene % (norm: %).',
            v_qry.query_name, v_qry.min_version, v_qry.max_version, v_min_ver_big, v_max_ver_big,
            p_id_server, v_srv.server_version_raw, v_srv_ver_big;
        RETURN;
    END IF;

    -- 3. Resolver Base de Datos Destino (Soporta inventario de hoy o fallback al último inventario conocido con status=1)
    IF v_qry.lvl_exec = 'SERVER' OR NULLIF(trim(p_db_name), '') IS NULL THEN
        v_db_name := v_srv.default_db;
    ELSE
        SELECT d.db_name INTO v_db_name
        FROM fdw.cat_databases d
        WHERE d.ip_server      = v_srv.ip_server
          AND d.port           = v_srv.port
          AND lower(d.db_name) = lower(trim(p_db_name))
          AND d.status         = 1
        ORDER BY (d.date_insert >= current_date) DESC, d.date_insert DESC
        LIMIT 1;

        IF NOT FOUND THEN
            RAISE WARNING 'CRITICAL [TOPOLOGÍA]: La BD "%" no existe con status=1 en fdw.cat_databases para %:%.', trim(p_db_name), v_srv.ip_text, v_srv.port;
            RETURN;
        END IF;
    END IF;

    -- 4. Construir Lista de Columnas
    SELECT string_agg(format('%I', c.column_name), ', ' ORDER BY c.column_order),
           string_agg(format('    %I %s', c.column_name, c.data_type), E',\n' ORDER BY c.column_order)
    INTO v_insert_cols, v_typed_cols_def
    FROM fdw.cat_target_columns c
    WHERE c.id_target_table = v_qry.id_target_table;

    IF v_insert_cols IS NULL THEN
        RAISE WARNING 'CRITICAL [METADATOS]: La tabla destino %.% no tiene columnas en fdw.cat_target_columns.', v_qry.target_schema, v_qry.target_table;
        RETURN;
    END IF;

    -- 5. Cargar Configuración Global y Calcular Válvula de Retardo Efectiva
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'application_name'), 'SQLMeta Tracker') INTO v_app_name;
    SELECT COALESCE((v_srv.custom_params ->> 'connection_timeout')::INT, (SELECT value::INT FROM fdw.config WHERE name = 'default_connection_timeout'), 3) INTO v_conn_timeout;
    SELECT COALESCE(v_qry.statement_timeout_ms, (SELECT value::INT FROM fdw.config WHERE name = 'default_statement_timeout'), 1200000) INTO v_stmt_timeout;
    SELECT COALESCE(v_qry.lock_timeout_ms, (SELECT value::INT FROM fdw.config WHERE name = 'default_lock_timeout'), 5000) INTO v_lock_timeout;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'default_client_encoding'), 'utf8') INTO v_client_encoding;
    SELECT COALESCE(v_srv.custom_params ->> 'sslmode', (SELECT value FROM fdw.config WHERE name = 'default_sslmode'), 'prefer') INTO v_sslmode;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'user_mapping_tds_fdw'), 'postgres') INTO v_user_mapping;
    SELECT COALESCE(v_srv.custom_params ->> 'tds_version', (SELECT value FROM fdw.config WHERE name = 'tds_version'), '7.4') INTO v_tds_version;
    SELECT COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'max_fetch_delay_ms'), 5000) INTO v_max_delay_ms;

    v_eff_delay_ms := LEAST(
        GREATEST(
            CASE WHEN v_qry.fetch_delay_ms > 0 THEN v_qry.fetch_delay_ms
                 ELSE COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_fetch_delay_ms'), 0)
            END,
            0
        ),
        v_max_delay_ms
    );

    -- 6. Descifrar Contraseña en Memoria Privada RAM
    v_vault_key := COALESCE(NULLIF(p_vault_key, ''), NULLIF(current_setting('fdw.vault_key', true), ''));
    IF v_vault_key IS NULL THEN
        RAISE WARNING 'CRITICAL [SEGURIDAD]: Llave de bóveda no proporcionada (p_vault_key o SET fdw.vault_key).';
        RETURN;
    END IF;

    BEGIN
        v_plain_password := fdw.pgp_sym_decrypt(v_srv.auth_password, v_vault_key);
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'CRITICAL [BÓVEDA]: Fallo al descifrar la credencial con la llave proporcionada.';
        RETURN;
    END;

    v_clean_query    := regexp_replace(trim(v_qry.query), ';\s*$', '');
    v_batch_group_id := abs(hashtextextended(format('%s|%s|%s|%s', pg_backend_pid(), clock_timestamp(), p_id_server, p_id_query), 0));

    IF p_verbose THEN
        RAISE NOTICE '[VANGUARD] Objetivo validado -> Motor=% | Host=%:% | BD=% | Versión=% (norm: %) | Ingesta=%.% | BatchSize=% | Delay=%ms',
            v_srv.dbms_name, v_srv.ip_text, v_srv.port, v_db_name, v_srv.server_version_raw, v_srv_ver_big,
            v_qry.target_schema, v_ingest_table, v_qry.fetch_batch_size, v_eff_delay_ms;
    END IF;

    -- =====================================================================================
    -- RAMA A: POSTGRESQL (dblink con COMMIT real por lote y query_exec forense completo)
    -- =====================================================================================
    IF v_srv.dbms_name = 'POSTGRESQL' THEN
        v_conninfo := format(
            'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
            fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(v_db_name), v_srv.port,
            fdw.fn_escape_conninfo_val(v_srv.ip_text), fdw.fn_escape_conninfo_val(v_srv.auth_user),
            fdw.fn_escape_conninfo_val(v_plain_password), fdw.fn_escape_conninfo_val(v_sslmode), v_conn_timeout
        );

        v_conninfo_masked := format(
            'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
            fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(v_db_name), v_srv.port,
            fdw.fn_escape_conninfo_val(v_srv.ip_text), fdw.fn_escape_conninfo_val(v_srv.auth_user),
            fdw.fn_escape_conninfo_val('*********'), fdw.fn_escape_conninfo_val(v_sslmode), v_conn_timeout
        );

        v_remote_header := format('SET statement_timeout = %s; SET client_encoding = %L;', v_stmt_timeout, v_client_encoding);
        IF v_srv_major_num >= 10.00 THEN
            v_remote_header := v_remote_header || format(' SET lock_timeout = %s;', v_lock_timeout);
        END IF;

        IF v_qry.fetch_batch_size > 0 THEN
            v_conn_name   := format('conn_s%s_q%s_p%s', v_srv.id_server, v_qry.id_query, pg_backend_pid());
            v_cursor_name := format('cur_s%s_q%s_p%s',  v_srv.id_server, v_qry.id_query, pg_backend_pid());

            v_debug_sql := format($sql$
-- [PG CURSOR DEBUG | Batch=%s | Delay=%sms]
SELECT fdw.dblink_connect(%L, %L);
SELECT fdw.dblink_exec(%L, %L);
SELECT fdw.dblink_open(%L, %L, %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, t.*
FROM fdw.dblink_fetch(%L, %L, %s) AS t (
%s
);
            $sql$,
                v_qry.fetch_batch_size, v_eff_delay_ms,
                v_conn_name, v_conninfo_masked,
                v_conn_name, v_remote_header,
                v_conn_name, v_cursor_name, v_clean_query,
                v_qry.target_schema, v_ingest_table, v_insert_cols,
                v_srv.ip_text, v_srv.port,
                v_conn_name, v_cursor_name, v_qry.fetch_batch_size,
                v_typed_cols_def
            );

            IF p_verbose THEN
                RAISE NOTICE '[PG-CURSOR] Abriendo conexión "%" y cursor "%" (group_id=%)...', v_conn_name, v_cursor_name, v_batch_group_id;
            END IF;

            BEGIN
                IF v_conn_name = ANY(COALESCE(fdw.dblink_get_connections(), ARRAY[]::TEXT[])) THEN
                    PERFORM fdw.dblink_disconnect(v_conn_name);
                END IF;
                PERFORM fdw.dblink_connect(v_conn_name, v_conninfo);
                PERFORM fdw.dblink_exec(v_conn_name, v_remote_header);
                PERFORM fdw.dblink_open(v_conn_name, v_cursor_name, v_clean_query);
            EXCEPTION WHEN OTHERS THEN
                v_err_msg := SQLERRM;
                IF p_verbose THEN
                    RAISE WARNING '[PG-CURSOR] Error al conectar/abrir cursor: %', v_err_msg;
                END IF;
                IF v_conn_name = ANY(COALESCE(fdw.dblink_get_connections(), ARRAY[]::TEXT[])) THEN
                    BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                END IF;
                INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                VALUES (p_task_id, v_batch_group_id, 1, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
                COMMIT;
                RETURN;
            END;

            LOOP
                v_fetch_seq   := v_fetch_seq + 1;
                v_batch_start := clock_timestamp();
                v_rows_batch  := 0;

                v_exec_sql := format($sql$
                    INSERT INTO %I.%I (ip_server, port, %s)
                    SELECT %L::INET, %s::INT, t.*
                    FROM fdw.dblink_fetch(%L, %L, %s) AS t (
%s
                    );
                $sql$,
                    v_qry.target_schema, v_ingest_table, v_insert_cols,
                    v_srv.ip_text, v_srv.port,
                    v_conn_name, v_cursor_name, v_qry.fetch_batch_size,
                    v_typed_cols_def
                );

                BEGIN
                    EXECUTE v_exec_sql;
                    GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                    v_total_rows_term := v_total_rows_term + v_rows_batch;
                    v_is_last := (v_rows_batch < v_qry.fetch_batch_size);

                    INSERT INTO fdw.log_exec_query (
                        task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                        status, rows_affected, error_msg, query_exec, start_time
                    ) VALUES (
                        p_task_id, v_batch_group_id, v_fetch_seq, v_is_last, p_id_server, p_id_query, v_db_name,
                        'OK', v_rows_batch, NULL, NULL, v_batch_start
                    );
                EXCEPTION
                    WHEN QUERY_CANCELED THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[PG-CURSOR] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        INSERT INTO fdw.log_exec_query (
                            task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                            status, rows_affected, error_msg, query_exec, start_time
                        ) VALUES (
                            p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name,
                            'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start
                        );
                        COMMIT;
                        RETURN;
                    WHEN OTHERS THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[PG-CURSOR] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;
                        INSERT INTO fdw.log_exec_query (
                            task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                            status, rows_affected, error_msg, query_exec, start_time
                        ) VALUES (
                            p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name,
                            'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start
                        );
                        COMMIT;
                        RETURN;
                END;

                COMMIT;

                IF p_verbose THEN
                    RAISE NOTICE '[PG-CURSOR] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                        v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
                END IF;

                EXIT WHEN v_is_last;

                IF v_eff_delay_ms > 0 THEN
                    IF p_verbose THEN
                        RAISE NOTICE '[PG-CURSOR] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                    END IF;
                    PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
                END IF;
            END LOOP;

            BEGIN PERFORM fdw.dblink_close(v_conn_name, v_cursor_name); EXCEPTION WHEN OTHERS THEN NULL; END;
            BEGIN PERFORM fdw.dblink_disconnect(v_conn_name); EXCEPTION WHEN OTHERS THEN NULL; END;

            IF p_verbose THEN
                RAISE NOTICE '[PG-CURSOR] Finalizado con éxito -> Total lotes=% | Total filas=%', v_fetch_seq, v_total_rows_term;
            END IF;
            RETURN;

        ELSE
            v_batch_start := clock_timestamp();
            v_debug_sql   := format($sql$
INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, t.*
FROM fdw.dblink(%L, %L) AS t (
%s
);
            $sql$,
                v_qry.target_schema, v_ingest_table, v_insert_cols,
                v_srv.ip_text, v_srv.port,
                v_conninfo_masked, v_remote_header || E'\n' || v_clean_query,
                v_typed_cols_def
            );

            v_exec_sql := format($sql$
                INSERT INTO %I.%I (ip_server, port, %s)
                SELECT %L::INET, %s::INT, t.*
                FROM fdw.dblink(%L, %L) AS t (
%s
                );
            $sql$,
                v_qry.target_schema, v_ingest_table, v_insert_cols,
                v_srv.ip_text, v_srv.port,
                v_conninfo, v_remote_header || E'\n' || v_clean_query,
                v_typed_cols_def
            );

            IF p_verbose THEN
                RAISE NOTICE '[PG-DIRECT] Ejecutando extracción directa (Single-Shot)...';
            END IF;

            BEGIN
                EXECUTE v_exec_sql;
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

                INSERT INTO fdw.log_exec_query (
                    task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                    status, rows_affected, error_msg, query_exec, start_time
                ) VALUES (
                    p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name,
                    'OK', v_rows_batch, NULL, NULL, v_batch_start
                );

                IF p_verbose THEN
                    RAISE NOTICE '[PG-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
                END IF;
            EXCEPTION
                WHEN QUERY_CANCELED THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[PG-DIRECT] Cancelado: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[PG-DIRECT] Error: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            END;

            COMMIT;
            RETURN;
        END IF;
    END IF;

    -- =====================================================================================
    -- RAMA B: SQL SERVER (tds_fdw con Paginación Remota + query_exec forense completo)
    -- =====================================================================================
    IF v_srv.dbms_name = 'SQLSERVER' THEN
        v_srv_md5    := md5(format('SRV|%s|%s|%s|%s|%s|%s',  v_srv.id_server, v_qry.id_query, v_db_name, pg_backend_pid(), clock_timestamp(), random()));
        v_ftbl_md5   := md5(format('FTBL|%s|%s|%s|%s|%s|%s', v_srv.id_server, v_qry.id_query, v_db_name, pg_backend_pid(), clock_timestamp(), random()));
        v_has_keyset := (v_qry.pagination_column IS NOT NULL);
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
SELECT %L::INET, %s::INT, * FROM "fdw".%I;

-- ##### Borrando los registros #####
-- DROP FOREIGN TABLE "fdw".%I;
-- DROP USER MAPPING FOR postgres SERVER  %I;
-- DROP SERVER %I;
        $sql$,
            v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, v_db_name, v_tds_version,
            v_user_mapping, v_srv_md5, v_srv.auth_user,
            v_srv_md5, v_srv_md5,
            v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query,
            v_qry.target_schema, v_ingest_table, v_insert_cols,
            v_srv.ip_text, v_srv.port, v_ftbl_md5, v_ftbl_md5, v_srv_md5, v_srv_md5
        );

        IF p_verbose THEN
            RAISE NOTICE '[MSSQL-TDS] Creando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
        END IF;

        BEGIN
            EXECUTE format($sql$
                CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (
                    servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8'
                );
            $sql$, v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, v_db_name, v_tds_version);

            EXECUTE format($sql$
                CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);
            $sql$, v_user_mapping, v_srv_md5, v_srv.auth_user, v_plain_password);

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
            IF p_verbose THEN
                RAISE WARNING '[MSSQL-TDS] Error creando objetos efímeros: %', v_err_msg;
            END IF;
            BEGIN EXECUTE format('DROP FOREIGN TABLE IF EXISTS "fdw".%I', v_ftbl_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            BEGIN EXECUTE format('DROP USER MAPPING IF EXISTS FOR %I SERVER %I', v_user_mapping, v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
            INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
            VALUES (p_task_id, CASE WHEN v_qry.fetch_batch_size > 0 THEN v_batch_group_id ELSE NULL END, CASE WHEN v_qry.fetch_batch_size > 0 THEN 1 ELSE 0 END, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), clock_timestamp());
            COMMIT;
            RETURN;
        END;

        COMMIT;

        IF v_qry.fetch_batch_size > 0 THEN
            IF p_verbose THEN
                RAISE NOTICE '[MSSQL-PAGED] Iniciando paginación remota -> Estrategia=% | group_id=%',
                    CASE WHEN v_has_keyset THEN 'KEYSET (' || v_qry.pagination_column || ')' ELSE 'OFFSET/FETCH' END,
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
                            v_qry.fetch_batch_size, v_clean_query, v_qry.pagination_column
                        );
                    ELSE
                        v_page_query := format(
                            E'SELECT TOP (%s) _sub.* FROM (\n%s\n) AS _sub WHERE _sub.%I > %L ORDER BY _sub.%I ASC;',
                            v_qry.fetch_batch_size, v_clean_query, v_qry.pagination_column, v_last_key_val, v_qry.pagination_column
                        );
                    END IF;
                ELSE
                    v_page_query := format(
                        E'SELECT _sub.* FROM (\n%s\n) AS _sub ORDER BY 1 OFFSET %s ROWS FETCH NEXT %s ROWS ONLY;',
                        v_clean_query, v_offset_rows, v_qry.fetch_batch_size
                    );
                END IF;

                v_debug_sql := format($sql$
CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set 'UTF-8');
CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password '*********');
CREATE FOREIGN TABLE "fdw".%I (
%s
) SERVER %I OPTIONS (row_estimate_method 'execute', query %L);

INSERT INTO %I.%I (ip_server, port, %s)
SELECT %L::INET, %s::INT, * FROM "fdw".%I;
                $sql$,
                    v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, v_db_name, v_tds_version,
                    v_user_mapping, v_srv_md5, v_srv.auth_user,
                    v_ftbl_md5, v_typed_cols_def, v_srv_md5, v_page_query,
                    v_qry.target_schema, v_ingest_table, v_insert_cols,
                    v_srv.ip_text, v_srv.port, v_ftbl_md5
                );

                BEGIN
                    EXECUTE format('ALTER FOREIGN TABLE "fdw".%I OPTIONS (SET query %L);', v_ftbl_md5, v_page_query);

                    IF v_has_keyset THEN
                        EXECUTE format($sql$
                            WITH _batch AS (
                                INSERT INTO %I.%I (ip_server, port, %s)
                                SELECT %L::INET, %s::INT, * FROM "fdw".%I
                                RETURNING %I::TEXT AS _k
                            )
                            SELECT COUNT(*), MAX(_k) FROM _batch;
                        $sql$,
                            v_qry.target_schema, v_ingest_table, v_insert_cols,
                            v_srv.ip_text, v_srv.port, v_ftbl_md5,
                            v_qry.pagination_column
                        ) INTO v_rows_batch, v_next_key_val;

                        IF v_next_key_val IS NOT NULL THEN
                            v_last_key_val := v_next_key_val;
                        END IF;
                    ELSE
                        EXECUTE format($sql$
                            INSERT INTO %I.%I (ip_server, port, %s)
                            SELECT %L::INET, %s::INT, * FROM "fdw".%I;
                        $sql$,
                            v_qry.target_schema, v_ingest_table, v_insert_cols,
                            v_srv.ip_text, v_srv.port, v_ftbl_md5
                        );
                        GET DIAGNOSTICS v_rows_batch = ROW_COUNT;
                        v_offset_rows := v_offset_rows + v_rows_batch;
                    END IF;

                    v_total_rows_term := v_total_rows_term + v_rows_batch;
                    v_is_last := (v_rows_batch < v_qry.fetch_batch_size);

                    INSERT INTO fdw.log_exec_query (
                        task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                        status, rows_affected, error_msg, query_exec, start_time
                    ) VALUES (
                        p_task_id, v_batch_group_id, v_fetch_seq, v_is_last, p_id_server, p_id_query, v_db_name,
                        'OK', v_rows_batch, NULL, NULL, v_batch_start
                    );
                EXCEPTION
                    WHEN QUERY_CANCELED THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[MSSQL-PAGED] Cancelado en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                        VALUES (p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                        COMMIT;
                        EXIT;
                    WHEN OTHERS THEN
                        v_err_msg := SQLERRM;
                        IF p_verbose THEN
                            RAISE WARNING '[MSSQL-PAGED] Error en Fetch #%: %', v_fetch_seq, v_err_msg;
                        END IF;
                        INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                        VALUES (p_task_id, v_batch_group_id, v_fetch_seq, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                        COMMIT;
                        EXIT;
                END;

                COMMIT;

                IF p_verbose THEN
                    RAISE NOTICE '[MSSQL-PAGED] Fetch #% -> Filas lote=% | Acumuladas=% | Último=% | COMMIT OK',
                        v_fetch_seq, v_rows_batch, v_total_rows_term, v_is_last;
                END IF;

                EXIT WHEN v_is_last;

                IF v_eff_delay_ms > 0 THEN
                    IF p_verbose THEN
                        RAISE NOTICE '[MSSQL-PAGED] Aplicando pausa anti-saturación de %ms...', v_eff_delay_ms;
                    END IF;
                    PERFORM pg_sleep(v_eff_delay_ms / 1000.0);
                END IF;
            END LOOP;
        ELSE
            v_batch_start := clock_timestamp();

            IF p_verbose THEN
                RAISE NOTICE '[MSSQL-DIRECT] Ejecutando extracción directa (Single-Shot)...';
            END IF;

            BEGIN
                EXECUTE format($sql$
                    INSERT INTO %I.%I (ip_server, port, %s)
                    SELECT %L::INET, %s::INT, * FROM "fdw".%I;
                $sql$,
                    v_qry.target_schema, v_ingest_table, v_insert_cols,
                    v_srv.ip_text, v_srv.port, v_ftbl_md5
                );
                GET DIAGNOSTICS v_rows_batch = ROW_COUNT;

                INSERT INTO fdw.log_exec_query (
                    task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name,
                    status, rows_affected, error_msg, query_exec, start_time
                ) VALUES (
                    p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name,
                    'OK', v_rows_batch, NULL, NULL, v_batch_start
                );

                IF p_verbose THEN
                    RAISE NOTICE '[MSSQL-DIRECT] Completado -> Filas insertadas=%', v_rows_batch;
                END IF;
            EXCEPTION
                WHEN QUERY_CANCELED THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[MSSQL-DIRECT] Cancelado: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'CANCELED', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
                WHEN OTHERS THEN
                    v_err_msg := SQLERRM;
                    IF p_verbose THEN
                        RAISE WARNING '[MSSQL-DIRECT] Error: %', v_err_msg;
                    END IF;
                    INSERT INTO fdw.log_exec_query (task_id, batch_group_id, fetch_seq, is_last_fetch, id_server, id_query, db_name, status, rows_affected, error_msg, query_exec, start_time)
                    VALUES (p_task_id, NULL, 0, TRUE, p_id_server, p_id_query, v_db_name, 'ERROR', 0, v_err_msg, trim(v_debug_sql), v_batch_start);
            END;

            COMMIT;
        END IF;

        IF p_verbose THEN
            RAISE NOTICE '[MSSQL-TDS] Limpiando objetos efímeros MD5 -> Server="%" | ForeignTable="fdw"."%"', v_srv_md5, v_ftbl_md5;
        END IF;

        BEGIN EXECUTE format('DROP FOREIGN TABLE IF EXISTS "fdw".%I', v_ftbl_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN EXECUTE format('DROP USER MAPPING IF EXISTS FOR %I SERVER %I', v_user_mapping, v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        COMMIT;
        RETURN;
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_execute_remote_query(INT, INT, VARCHAR, TEXT, BOOLEAN, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_execute_remote_query(INT, INT, VARCHAR, TEXT, BOOLEAN, BIGINT) IS
'¿QUÉ HACE?: Ejecuta una consulta remota en PostgreSQL (dblink) o SQL Server (tds_fdw) y guarda el resultado en su tabla destino local.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); inserta los datos en la tabla destino, audita en fdw.log_exec_query y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Valida servidor/query/versión/BD, descifra la credencial en RAM, extrae directo o paginado por lotes con COMMIT y limpia conexiones efímeras.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_id_query (INT, obligatorio): ID de la consulta en fdw.cat_queries.
- p_db_name (VARCHAR, default NULL): Base de datos destino; NULL usa default_db del servidor.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL lee SET fdw.vault_key.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso detallado en consola | FALSE = Silencioso.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks; NULL en ejecuciones manuales.';


REVOKE ALL ON SCHEMA fdw FROM PUBLIC;


 
 
/* =========================================================================================
   DBA SQUAD: VANGUARD BLACK-OPS — REGISTRO OFICIAL DE cat_databases Y cat_versions
   Maestras en: fdw | Particiones en: prttb | Estructura homologada sin id_exec
========================================================================================= */
 
-- 2. Registrar en fdw.cat_target_tables (is_partitioned = TRUE -> Maestra en fdw, particiones en prttb)
INSERT INTO fdw.cat_target_tables (target_schema, target_table, is_partitioned, description)
VALUES 
    ('fdw', 'cat_databases', TRUE, 'Inventario diario particionado de bases de datos y su estatus por servidor'),
    ('fdw', 'cat_versions',  TRUE, 'Inventario diario particionado de versiones de motor por servidor')
ON CONFLICT (target_schema, target_table) DO UPDATE
SET is_partitioned = EXCLUDED.is_partitioned,
    description    = EXCLUDED.description,
    is_active      = TRUE;

-- 3. Registrar sus columnas exactas en fdw.cat_target_columns
--    fdw.cat_databases quedará con: id, ip_server, port, db_name, status, date_insert
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'db_name', 'VARCHAR(255)'),
    (2, 'status',  'INTEGER')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'fdw' AND t.target_table = 'cat_databases'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

--    fdw.cat_versions quedará con: id, ip_server, port, version, date_insert
INSERT INTO fdw.cat_target_columns (id_target_table, column_order, column_name, data_type)
SELECT t.id_target_table, v.ord, v.col, v.dtype
FROM fdw.cat_target_tables t
CROSS JOIN (VALUES
    (1, 'version', 'VARCHAR(255)')
) AS v(ord, col, dtype)
WHERE t.target_schema = 'fdw' AND t.target_table = 'cat_versions'
ON CONFLICT (id_target_table, column_name) DO UPDATE
SET column_order = EXCLUDED.column_order,
    data_type    = EXCLUDED.data_type;

-- 4. Crear físicamente las tablas maestras en fdw y sus 13 particiones en prttb
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'fdw', p_target_table => 'cat_databases', p_verbose => TRUE);
SELECT * FROM fdw.fn_provision_target_table(p_target_schema => 'fdw', p_target_table => 'cat_versions',  p_verbose => TRUE);

-- Índices particionados esbeltos para búsqueda instantánea del día (Sin basura redundante)
CREATE INDEX IF NOT EXISTS idx_fdw_cat_databases_lookup
ON fdw.cat_databases (ip_server, port, db_name, status, date_insert DESC);

CREATE INDEX IF NOT EXISTS idx_fdw_cat_versions_lookup
ON fdw.cat_versions (ip_server, port, date_insert DESC);

-- 5. Registrar tus 4 consultas exactas para POSTGRESQL y SQLSERVER en fdw.cat_queries
INSERT INTO fdw.cat_queries (
    id_dbms, id_target_table, query_name, query, lvl_exec, fetch_batch_size, min_version, max_version, description
)
VALUES
    -- PostgreSQL: Bases de datos y Versión
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_databases'),
        'cat_databases',
        'select datname as db_name, 1 as status from pg_database where not datname in(''template0'',''template1'')',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta las bases de datos y estatus en PostgreSQL excluyendo templates'
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'POSTGRESQL'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_versions'),
        'cat_versions',
        'select setting as version from pg_settings where name = ''server_version''',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta server_version desde pg_settings en PostgreSQL'
    ),
    -- SQL Server: Bases de datos y Versión
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_databases'),
        'cat_databases',
        'select name as db_name, case when state_desc = ''ONLINE'' then 1 else 0 end as status from sys.databases',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta las bases de datos y estatus ONLINE/OFFLINE en SQL Server'
    ),
    (
        (SELECT id_dbms FROM fdw.cat_dbms WHERE name = 'SQLSERVER'),
        (SELECT id_target_table FROM fdw.cat_target_tables WHERE target_schema = 'fdw' AND target_table = 'cat_versions'),
        'cat_versions',
        'select cast(serverproperty(''productversion'') as varchar) as version',
        'SERVER', 0, 0.00, 999.99,
        'Recolecta productversion mediante SERVERPROPERTY en SQL Server'
    )
ON CONFLICT (id_dbms, query_name, min_version, max_version) DO UPDATE
SET query           = EXCLUDED.query,
    id_target_table = EXCLUDED.id_target_table,
    is_active       = TRUE;




/* =========================================================================================
   NOMBRE      : fdw.fn_trg_sync_server_version
   ¿QUÉ HACE?  : Función disparadora (Trigger) que mantiene actualizada automáticamente la columna
                 server_version en fdw.cat_servers cada vez que se inserta una versión recién
                 descubierta en fdw.cat_versions.
   ¿QUÉ RETORNA?:
                 Retorna NULL (Trigger AFTER INSERT FOR EACH ROW).
   FUNCIONAMIENTO:
                 Limpia la cadena de versión recién insertada (extrayendo solo números y puntos)
                 y actualiza fdw.cat_servers si el valor cambió respecto al almacenado.

   PARÁMETROS  :
   - No recibe parámetros directos (utiliza el registro automático NEW del trigger).
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.fn_trg_sync_server_version()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    v_clean_version VARCHAR(50);
BEGIN
    -- Extraer versión numérica limpia (ej. '15.0.4510.2' o '17.4' desde cadenas completas)
    v_clean_version := NULLIF(substring(NEW.version FROM '([0-9]+(?:\.[0-9]+)*)'), '');

    IF v_clean_version IS NOT NULL THEN
        UPDATE fdw.cat_servers
        SET server_version = v_clean_version
        WHERE ip_server = NEW.ip_server
          AND port      = NEW.port
          AND server_version IS DISTINCT FROM v_clean_version;
    END IF;

    RETURN NULL;
END;
$$;


REVOKE EXECUTE ON FUNCTION fdw.fn_trg_sync_server_version() FROM PUBLIC;


COMMENT ON FUNCTION fdw.fn_trg_sync_server_version() IS
'¿QUÉ HACE?: Trigger que sincroniza automáticamente fdw.cat_servers.server_version cada vez que se inserta un registro en fdw.cat_versions.
¿QUÉ RETORNA?: Retorna NULL (función TRIGGER AFTER INSERT).
FUNCIONAMIENTO: Extrae la versión numérica limpia de NEW.version y actualiza cat_servers si es distinta.
PARÁMETROS: Ninguno (usa el contexto NEW del trigger).';

-- DROP TRIGGER IF EXISTS trg_sync_cat_servers_version ON fdw.cat_versions;
CREATE TRIGGER trg_sync_cat_servers_version
AFTER INSERT ON fdw.cat_versions
FOR EACH ROW
EXECUTE FUNCTION fdw.fn_trg_sync_server_version();



-- =========================================================================================
-- 1. CATÁLOGO MAESTRO DE CICLOS DE EJECUCIÓN: fdw.cat_schedules
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.cat_schedules (
    id_schedule     SERIAL PRIMARY KEY,
    schedule_code   VARCHAR(30)  UNIQUE NOT NULL, -- 'DAILY', 'WEEKLY', 'BIWEEKLY', 'MONTHLY', 'QUARTERLY', 'YEARLY', 'ON_DEMAND'
    schedule_name   VARCHAR(100) NOT NULL,
    day_of_week     SMALLINT     NULL CHECK (day_of_week BETWEEN 1 AND 7), -- ISO: 1 = Lunes ... 7 = Domingo
    days_of_month   SMALLINT[]   NULL,                                     -- Ej: '{1}' o '{1,15}' (NULL = Todos los días)
    months_of_year  SMALLINT[]   NULL,                                     -- Ej: '{1,4,7,10}' (NULL = Todos los meses)
    is_automatic    BOOLEAN      NOT NULL DEFAULT TRUE,                    -- FALSE = Solo invocación manual ('ON_DEMAND')
    description     TEXT,
    is_active       BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp()
);

COMMENT ON TABLE fdw.cat_schedules 
IS 'Catálogo maestro de reglas matemáticas de disparo por calendario.';

INSERT INTO fdw.cat_schedules (
    schedule_code, schedule_name, day_of_week, days_of_month, months_of_year, is_automatic, description
) VALUES
    ('DAILY',     'Ejecución Diaria',             NULL, NULL,         NULL,              TRUE,  'Dispara todos los días del año.'),
    ('WEEKLY',    'Ejecución Semanal (Domingo)',  7,    NULL,         NULL,              TRUE,  'Dispara una vez por semana cada domingo (ISODOW = 7).'),
    ('BIWEEKLY',  'Ejecución Quincenal (1 y 15)', NULL, ARRAY[1,15],  NULL,              TRUE,  'Dispara los días 1 y 15 de cada mes.'),
    ('MONTHLY',   'Ejecución Mensual (Día 1)',    NULL, ARRAY[1],     NULL,              TRUE,  'Dispara el día 1 de cada mes.'),
    ('QUARTERLY', 'Ejecución Trimestral',         NULL, ARRAY[1],     ARRAY[1,4,7,10],   TRUE,  'Dispara el día 1 de Enero, Abril, Julio y Octubre.'),
    ('YEARLY',    'Ejecución Anual (1 Enero)',    NULL, ARRAY[1],     ARRAY[1],          TRUE,  'Dispara una vez al año el 1 de Enero.'),
    ('ON_DEMAND', 'Bajo Demanda (Manual)',        NULL, NULL,         NULL,              FALSE, 'Excluida del disparo automático; solo ejecución manual.')
ON CONFLICT (schedule_code) DO UPDATE
SET schedule_name  = EXCLUDED.schedule_name,
    day_of_week    = EXCLUDED.day_of_week,
    days_of_month  = EXCLUDED.days_of_month,
    months_of_year = EXCLUDED.months_of_year,
    is_automatic   = EXCLUDED.is_automatic,
    description    = EXCLUDED.description,
    is_active      = TRUE;


-- =========================================================================================
-- 2. REGLAS DE AGENDA Y ALCANCE GRANULAR: fdw.cat_query_schedules
-- =========================================================================================

CREATE TABLE IF NOT EXISTS fdw.cat_query_schedules (
    id_query_schedule SERIAL PRIMARY KEY,
    id_query          INT          NOT NULL REFERENCES fdw.cat_queries(id_query)     ON DELETE RESTRICT,
    id_schedule       INT          NOT NULL REFERENCES fdw.cat_schedules(id_schedule) ON DELETE RESTRICT,
    rule_type         VARCHAR(10)  NOT NULL DEFAULT 'INCLUDE' CHECK (rule_type IN ('INCLUDE', 'EXCLUDE')),
    environment       VARCHAR(20)  NULL,                                             -- NULL = Todos | Ej: 'PROD', 'QA', 'LAB'
    id_server         INT          NULL     REFERENCES fdw.cat_servers(id_server)     ON DELETE RESTRICT, -- NULL = Todos los servidores
    db_name           VARCHAR(255) NULL,                                             -- NULL = Todas las BDs | Ej: 'pruebas_db'
    db_pattern        VARCHAR(255) NULL,                                             -- NULL = Sin patrón | Ej: '%_copia', 'temp_%' (ILIKE)
    priority          INT          NOT NULL DEFAULT 100 CHECK (priority > 0),        -- Menor número = Mayor prioridad de despacho
    description       TEXT,
    is_active         BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),

    -- Integridad de reglas: no mezclar db_name exacto y db_pattern en la misma fila
    CONSTRAINT chk_qs_db_target_exclusive
        CHECK (NOT (NULLIF(trim(db_name), '') IS NOT NULL AND NULLIF(trim(db_pattern), '') IS NOT NULL)),

    -- Una regla EXCLUDE debe acotar al menos un criterio (ambiente, servidor, BD exacta o patrón de BD)
    CONSTRAINT chk_qs_exclude_requires_scope
        CHECK (
            rule_type <> 'EXCLUDE'
            OR NULLIF(trim(environment), '') IS NOT NULL
            OR id_server IS NOT NULL
            OR NULLIF(trim(db_name), '') IS NOT NULL
            OR NULLIF(trim(db_pattern), '') IS NOT NULL
        )
);

-- Índice único funcional que impide reglas duplicadas incluso cuando hay columnas NULL
CREATE UNIQUE INDEX IF NOT EXISTS uq_cat_query_schedules_rule_signature
ON fdw.cat_query_schedules (
    id_query,
    id_schedule,
    rule_type,
    COALESCE(upper(trim(environment)), '*'),
    COALESCE(id_server, -1),
    COALESCE(lower(trim(db_name)), '*'),
    COALESCE(lower(trim(db_pattern)), '*')
);

CREATE INDEX IF NOT EXISTS idx_cat_query_schedules_active_lookup
ON fdw.cat_query_schedules (id_query, id_schedule, rule_type, id_server)
WHERE is_active = TRUE;

COMMENT ON TABLE fdw.cat_query_schedules 
IS 'Matriz jerárquica de agenda y alcance (INCLUDE/EXCLUDE) por Ambiente, Servidor, Base de Datos exacta y Patrón ILIKE.';


-- =========================================================================================
-- 3. VISTA DE AUDITORÍA LEGIBLE DE REGLAS CONFIGURADAS: fdw.vw_query_schedules
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_query_schedules AS
SELECT qs.id_query_schedule,
       d.name                       AS dbms_name,
       q.id_query,
       q.query_name,
       q.lvl_exec,
       t.target_schema,
       t.target_table,
       sc.schedule_code,
       qs.rule_type,
       COALESCE(qs.environment, 'ALL_ENVS')                        AS scope_environment,
       COALESCE(s.ip_server::TEXT || ':' || s.port, 'ALL_SERVERS') AS scope_server,
       COALESCE(qs.db_name, qs.db_pattern, 'ALL_DATABASES')        AS scope_database,
       qs.priority,
       qs.is_active,
       qs.description
FROM fdw.cat_query_schedules qs
JOIN fdw.cat_queries q       ON q.id_query        = qs.id_query
JOIN fdw.cat_dbms d          ON d.id_dbms         = q.id_dbms
JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
JOIN fdw.cat_schedules sc    ON sc.id_schedule    = qs.id_schedule
LEFT JOIN fdw.cat_servers s  ON s.id_server       = qs.id_server;



/* =========================================================================================
   NOMBRE      : fdw.fn_get_scheduled_queries
   ¿QUÉ HACE?  : Calcula y retorna la lista exacta de consultas que deben ejecutarse hoy (o en una fecha
                 específica), indicando en qué servidor y en qué base de datos corre cada una.
   ¿QUÉ RETORNA?:
                 Retorna una TABLA (conjunto de filas) con 16 columnas que detallan cada tarea a
                 ejecutar: datos del servidor (id_server, ip_server, port, environment, dbms_name),
                 datos de la consulta (id_query, query_name, lvl_exec), base de datos destino
                 (target_db_name), tabla destino (target_schema, target_table) y parámetros de
                 ejecución (schedule_code, priority, fetch_batch_size, fetch_delay_ms,
                 process_timeout_sec).
   FUNCIONAMIENTO:
                 Revisa el calendario (diario, semanal, mensual, etc.), filtra los servidores
                 y bases de datos disponibles, verifica que la versión del motor sea compatible
                 y aplica las reglas de inclusión/exclusión (INCLUDE / EXCLUDE) sin repetir
                 tareas duplicadas.

   PARÁMETROS  :
   - p_run_date (DATE | Default: CURRENT_DATE):
       Fecha que se toma como referencia para saber qué tareas tocan ejecutar y qué chequeos
       de salud corresponden a ese día.

   - p_schedule_code (VARCHAR | Default: NULL):
       Permite filtrar o forzar un ciclo específico de ejecución.
       • NULL = Evalúa todos los ciclos automáticos que corresponden a p_run_date (ej. DAILY,
                WEEKLY, MONTHLY).
       • '<CÓDIGO>' (ej. 'MONTHLY', 'ON_DEMAND') = Ejecuta únicamente las tareas de ese ciclo,
         sin importar qué día de la semana o del mes sea.

   - p_server_ids (INT[] | Default: NULL):
       Filtra los servidores donde se va a ejecutar.
       • NULL = Toma en cuenta todos los servidores activos.
       • ARRAY[1, 5, ...] = Restringe la ejecución únicamente a los IDs de servidor indicados.

   - p_environment (VARCHAR | Default: NULL):
       Filtra por ambiente (ej. 'PROD', 'QA', 'LAB').
       • NULL = Incluye todos los ambientes.

   - p_require_healthy (BOOLEAN | Default: TRUE):
       Define si se exige que el servidor y sus bases de datos hayan pasado la revisión de salud
       del día (Discovery) antes de mandarles consultas.
       • TRUE  = Filtra solo servidores sanos hoy (tcp_ok=1, sql_ok=1) y bases de datos sanas hoy
                 (is_reachable=1 si discovery_enable_db_probe=true; si es false, usa el último
                 inventario disponible en cat_databases sin revisar cat_db_health).
       • FALSE = Omite por completo la revisión de salud y usa automáticamente el último
                 inventario de bases de datos y versiones guardado en cat_databases/cat_versions.
========================================================================================= */

CREATE OR REPLACE FUNCTION fdw.fn_get_scheduled_queries(
    p_run_date          DATE    DEFAULT CURRENT_DATE,
    p_schedule_code     VARCHAR DEFAULT NULL,  -- NULL = Todos los ciclos que tocan en p_run_date | Ej: 'MONTHLY' = Solo ese ciclo
    p_server_ids        INT[]   DEFAULT NULL,  -- NULL = Todos los servidores activos | O arreglo de IDs puntuales
    p_environment       VARCHAR DEFAULT NULL,  -- NULL = Todos los ambientes | Ej: 'PROD'
    p_require_healthy   BOOLEAN DEFAULT TRUE   -- TRUE = Filtra solo servidores (tcp_ok=1, sql_ok=1) y BDs (is_reachable=1 si discovery_enable_db_probe=true) | FALSE = Fallback al último inventario conocido en cat_databases
)
RETURNS TABLE(
    id_server           INT,
    ip_server           INET,
    port                INT,
    environment         VARCHAR,
    dbms_name           VARCHAR,
    id_query            INT,
    query_name          VARCHAR,
    lvl_exec            VARCHAR,
    target_db_name      VARCHAR,
    target_schema       VARCHAR,
    target_table        VARCHAR,
    schedule_code       VARCHAR,
    priority            INT,
    fetch_batch_size    INT,
    fetch_delay_ms      INT,
    process_timeout_sec INT
)
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
SET search_path = fdw, pg_catalog, pg_temp
AS $$
DECLARE
    v_dom              SMALLINT := EXTRACT(DAY FROM p_run_date)::SMALLINT;
    v_month            SMALLINT := EXTRACT(MONTH FROM p_run_date)::SMALLINT;
    v_isodow           SMALLINT := EXTRACT(ISODOW FROM p_run_date)::SMALLINT;
    v_sched_filt       VARCHAR  := NULLIF(upper(trim(p_schedule_code)), '');
    v_env_filt         VARCHAR  := NULLIF(upper(trim(p_environment)), '');
    v_db_probe_enabled BOOLEAN  := COALESCE((SELECT value::BOOLEAN FROM fdw.config WHERE name = 'discovery_enable_db_probe'), TRUE);
BEGIN
    RETURN QUERY
    WITH active_schedules AS (
        -- 1. Determinar qué ciclos (id_schedule) disparan en p_run_date (o el ciclo pedido explícitamente)
        SELECT sc.id_schedule,
               sc.schedule_code
        FROM fdw.cat_schedules sc
        WHERE sc.is_active = TRUE
          AND (
              (v_sched_filt IS NOT NULL AND upper(sc.schedule_code) = v_sched_filt)
              OR
              (
                  v_sched_filt IS NULL
                  AND sc.is_automatic = TRUE
                  AND (sc.day_of_week    IS NULL OR v_isodow = sc.day_of_week)
                  AND (sc.days_of_month  IS NULL OR v_dom    = ANY(sc.days_of_month))
                  AND (sc.months_of_year IS NULL OR v_month  = ANY(sc.months_of_year))
              )
          )
    ),
    eligible_servers AS (
        -- 1.5 Resolver una sola vez por servidor su salud diaria y su versión normalizada (BIGINT)
        SELECT s.id_server,
               s.id_dbms,
               s.ip_server,
               s.port,
               s.default_db,
               COALESCE(NULLIF(upper(trim(s.environment)), ''), 'PROD')::VARCHAR AS environment,
               d.name::VARCHAR                                                   AS dbms_name,
               ver.rdbms_code,
               fdw.fn_convert_versions(ver.rdbms_code, ver.eff_version_raw)      AS eff_version_big
        FROM fdw.cat_servers s
        JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
        CROSS JOIN LATERAL (
            SELECT CASE WHEN upper(d.name) = 'SQLSERVER' THEN 'MSSQL' ELSE 'PSQL' END AS rdbms_code,
                   COALESCE(
                       (SELECT substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)')
                        FROM fdw.cat_versions v
                        WHERE v.ip_server   = s.ip_server
                          AND v.port        = s.port
                          AND v.date_insert <  (p_run_date + INTERVAL '1 day')
                          AND (NOT (p_require_healthy AND v_db_probe_enabled) OR v.date_insert >= p_run_date)
                        ORDER BY v.date_insert DESC
                        LIMIT 1),
                       NULLIF(substring(s.server_version FROM '([0-9]+(?:\.[0-9]+)*)'), ''),
                       CASE WHEN upper(d.name) = 'SQLSERVER' THEN '15.0' ELSE '10.0' END
                   ) AS eff_version_raw
        ) ver
        LEFT JOIN LATERAL (
            SELECT sh.tcp_ok, sh.sql_ok
            FROM fdw.cat_server_health sh
            WHERE sh.id_server    = s.id_server
              AND sh.date_insert >= p_run_date
              AND sh.date_insert <  (p_run_date + INTERVAL '1 day')
            ORDER BY sh.date_insert DESC
            LIMIT 1
        ) srv_h ON p_require_healthy
        WHERE s.is_active    = TRUE
          AND d.is_supported = TRUE
          AND (p_server_ids IS NULL OR s.id_server = ANY(p_server_ids))
          AND (v_env_filt   IS NULL OR upper(COALESCE(s.environment, 'PROD')) = v_env_filt)
          AND (NOT p_require_healthy OR (COALESCE(srv_h.tcp_ok, 0) = 1 AND COALESCE(srv_h.sql_ok, 0) = 1))
    ),
    candidate_targets AS (
        -- 2. Expandir el universo físico válido (certificado hoy si p_require_healthy & discovery_enable_db_probe, o último inventario conocido)
        SELECT es.id_server,
               es.ip_server,
               es.port,
               es.environment,
               es.dbms_name,
               q.id_query,
               q.query_name,
               q.lvl_exec,
               CASE
                   WHEN q.lvl_exec = 'SERVER' THEN
                       COALESCE(NULLIF(trim(es.default_db), ''), CASE WHEN upper(es.dbms_name) = 'SQLSERVER' THEN 'master' ELSE 'postgres' END)
                   ELSE
                       db.db_name
               END::VARCHAR                                                      AS target_db_name,
               t.target_schema,
               t.target_table,
               q.fetch_batch_size,
               q.fetch_delay_ms,
               q.process_timeout_sec
        FROM eligible_servers es
        JOIN fdw.cat_queries q       ON q.id_dbms         = es.id_dbms
        JOIN fdw.cat_target_tables t ON t.id_target_table = q.id_target_table
        LEFT JOIN LATERAL (
            SELECT DISTINCT ON (lower(cdb.db_name)) cdb.db_name
            FROM fdw.cat_databases cdb
            WHERE q.lvl_exec      = 'DATABASE'
              AND cdb.ip_server   = es.ip_server
              AND cdb.port        = es.port
              AND cdb.status      = 1
              AND cdb.date_insert <  (p_run_date + INTERVAL '1 day')
              AND (
                  (
                      p_require_healthy
                      AND v_db_probe_enabled
                      AND cdb.date_insert >= p_run_date
                      AND COALESCE((
                          SELECT dbh.is_reachable
                          FROM fdw.cat_db_health dbh
                          WHERE dbh.ip_server      = cdb.ip_server
                            AND dbh.port           = cdb.port
                            AND lower(dbh.db_name) = lower(cdb.db_name)
                            AND dbh.date_insert   >= p_run_date
                            AND dbh.date_insert   <  (p_run_date + INTERVAL '1 day')
                          ORDER BY dbh.date_insert DESC
                          LIMIT 1
                      ), 0) = 1
                  )
                  OR
                  (
                      (NOT p_require_healthy OR NOT v_db_probe_enabled)
                      AND cdb.date_insert >= (
                          SELECT date_trunc('day', MAX(cdb_last.date_insert))
                          FROM fdw.cat_databases cdb_last
                          WHERE cdb_last.ip_server   = es.ip_server
                            AND cdb_last.port        = es.port
                            AND cdb_last.date_insert < (p_run_date + INTERVAL '1 day')
                      )
                  )
              )
            ORDER BY lower(cdb.db_name), cdb.date_insert DESC
        ) db ON (q.lvl_exec = 'DATABASE')
        WHERE q.is_active = TRUE
          AND t.is_active = TRUE
          AND (q.lvl_exec = 'SERVER' OR db.db_name IS NOT NULL)
          AND (
              q.query_name IN ('cat_versions', 'cat_databases')
              OR (
                  es.eff_version_big >= fdw.fn_convert_versions(es.rdbms_code, q.min_version)
                  AND es.eff_version_big <= fdw.fn_convert_versions(es.rdbms_code, q.max_version)
              )
          )
    ),
    evaluated_rules AS (
        -- 3. Evaluar las 4 Leyes de Precedencia (INCLUDE vs EXCLUDE, Especificidad de Servidor y BD)
        SELECT ct.*,
               asch.schedule_code,
               inc.priority,
               inc.specificity_score
        FROM candidate_targets ct
        CROSS JOIN active_schedules asch
        JOIN LATERAL (
            SELECT qs.priority,
                   (
                       (CASE WHEN qs.id_server IS NOT NULL THEN 100 ELSE 0 END) +
                       (CASE WHEN qs.environment IS NOT NULL THEN 20 ELSE 0 END) +
                       (CASE WHEN qs.db_name IS NOT NULL THEN 50
                             WHEN qs.db_pattern IS NOT NULL THEN 25
                             ELSE 0 END)
                   ) AS specificity_score
            FROM fdw.cat_query_schedules qs
            WHERE qs.id_query    = ct.id_query
              AND qs.id_schedule = asch.id_schedule
              AND qs.rule_type   = 'INCLUDE'
              AND qs.is_active   = TRUE
              AND (qs.environment IS NULL OR upper(trim(qs.environment)) = ct.environment)
              AND (qs.id_server   IS NULL OR qs.id_server = ct.id_server)
              AND (
                  ct.lvl_exec = 'SERVER'
                  OR (qs.db_name IS NULL AND qs.db_pattern IS NULL)
                  OR (qs.db_name IS NOT NULL AND lower(trim(qs.db_name)) = lower(ct.target_db_name))
                  OR (qs.db_pattern IS NOT NULL AND ct.target_db_name ILIKE trim(qs.db_pattern))
              )
            ORDER BY specificity_score DESC, qs.priority ASC
            LIMIT 1
        ) inc ON TRUE
        WHERE NOT EXISTS (
            SELECT 1
            FROM fdw.cat_query_schedules ex
            WHERE ex.id_query    = ct.id_query
              AND ex.id_schedule = asch.id_schedule
              AND ex.rule_type   = 'EXCLUDE'
              AND ex.is_active   = TRUE
              AND (ex.environment IS NULL OR upper(trim(ex.environment)) = ct.environment)
              AND (ex.id_server   IS NULL OR ex.id_server = ct.id_server)
              AND (
                  (ex.db_name IS NULL AND ex.db_pattern IS NULL)
                  OR (ex.db_name IS NOT NULL AND lower(trim(ex.db_name)) = lower(ct.target_db_name))
                  OR (ex.db_pattern IS NOT NULL AND ct.target_db_name ILIKE trim(ex.db_pattern))
              )
              AND (
                  (CASE WHEN ex.id_server IS NOT NULL THEN 100 ELSE 0 END) +
                  (CASE WHEN ex.environment IS NOT NULL THEN 20 ELSE 0 END) +
                  (CASE WHEN ex.db_name IS NOT NULL THEN 50
                        WHEN ex.db_pattern IS NOT NULL THEN 25
                        ELSE 0 END)
              ) >= inc.specificity_score
        )
    )
    -- 4. Deduplicar si múltiples ciclos (ej. DAILY + MONTHLY el día 1) activan la misma query sobre el mismo target
    SELECT DISTINCT ON (er.id_server, er.id_query, er.target_db_name)
           er.id_server,
           er.ip_server,
           er.port,
           er.environment,
           er.dbms_name,
           er.id_query,
           er.query_name,
           er.lvl_exec,
           er.target_db_name,
           er.target_schema,
           er.target_table,
           er.schedule_code,
           er.priority,
           er.fetch_batch_size,
           er.fetch_delay_ms,
           er.process_timeout_sec
    FROM evaluated_rules er
    ORDER BY er.id_server ASC,
             er.id_query ASC,
             er.target_db_name ASC,
             er.specificity_score DESC,
             er.priority ASC;

EXCEPTION
    WHEN QUERY_CANCELED THEN
        RAISE EXCEPTION 'CANCELED [GET_SCHEDULED_QUERIES]: Consulta de agenda cancelada.';
    WHEN OTHERS THEN
        RAISE EXCEPTION 'ERROR [GET_SCHEDULED_QUERIES]: %', SQLERRM;
END;
$$;

-- Blindaje Zero-Trust (Diego & Valeria)
REVOKE EXECUTE ON FUNCTION fdw.fn_get_scheduled_queries(DATE, VARCHAR, INT[], VARCHAR, BOOLEAN) FROM PUBLIC;
 
COMMENT ON FUNCTION fdw.fn_get_scheduled_queries(DATE, VARCHAR, INT[], VARCHAR, BOOLEAN) IS
'¿QUÉ HACE?: Calcula y retorna la lista exacta de consultas que deben ejecutarse en una fecha, indicando en qué servidor y base de datos corre cada una.
¿QUÉ RETORNA?: Retorna una TABLA con 16 columnas por cada tarea programada (id_server, ip_server, port, environment, dbms_name, id_query, query_name, lvl_exec, target_db_name, target_schema, target_table, schedule_code, priority, fetch_batch_size, fetch_delay_ms, process_timeout_sec).
FUNCIONAMIENTO: Revisa el calendario, filtra servidores/BDs, valida compatibilidad de versión y aplica reglas INCLUDE/EXCLUDE sin duplicados.
PARÁMETROS:
- p_run_date (DATE, default CURRENT_DATE): Fecha de referencia para evaluar el calendario y la salud del día.
- p_schedule_code (VARCHAR, default NULL): NULL = Todos los ciclos automáticos que tocan en p_run_date | Valor (ej. MONTHLY, ON_DEMAND) = Fuerza solo ese ciclo.
- p_server_ids (INT[], default NULL): NULL = Todos los servidores activos | Arreglo INT[] = Solo los IDs de servidor indicados.
- p_environment (VARCHAR, default NULL): NULL = Todos los ambientes | Ej. PROD, QA, LAB.
- p_require_healthy (BOOLEAN, default TRUE): TRUE = Filtra solo servidores (tcp_ok=1, sql_ok=1) y BDs (is_reachable=1 si discovery_enable_db_probe=true) certificados hoy | FALSE = Fallback al último inventario conocido en cat_databases sin validar salud.';


-- =========================================================================================
-- 1. TABLA PADRE DE ORQUESTACIÓN: fdw.jobs
-- =========================================================================================
CREATE TABLE IF NOT EXISTS fdw.jobs (
    job_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_type            VARCHAR(50)  NOT NULL,                    -- Ej: 'DISCOVERY_PIPELINE', 'FULL_AUTO_PIPELINE', 'SCHEDULE_MONTHLY'
    run_date            DATE         NOT NULL DEFAULT CURRENT_DATE,
    schedule_filter     VARCHAR(30)  NULL,                        -- NULL = Todos los ciclos del día | Ej: 'MONTHLY'
    orchestrator_pid    INT          NOT NULL,
    execution_params    JSONB        NOT NULL,
    status              VARCHAR(30)  NOT NULL DEFAULT 'RUNNING'
                        CHECK (status IN ('RUNNING', 'COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN')),
    total_tasks         INT          NOT NULL DEFAULT 0,
    tasks_succeeded     INT          NOT NULL DEFAULT 0,
    tasks_failed        INT          NOT NULL DEFAULT 0,
    started_at          TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    ended_at            TIMESTAMPTZ  NULL
);

CREATE INDEX IF NOT EXISTS idx_fdw_jobs_status
ON fdw.jobs (status, started_at DESC)
WHERE status = 'RUNNING';

CREATE INDEX IF NOT EXISTS idx_fdw_jobs_run_date
ON fdw.jobs (run_date DESC, job_id DESC);

COMMENT ON TABLE fdw.jobs 
IS 'Cabecera maestra de ejecuciones de los orquestadores pg_background (Discovery y Recolección Agendada).';


-- =========================================================================================
-- 2. TABLA HIJA DE TAREAS Y WORKERS: fdw.job_tasks
-- =========================================================================================
CREATE TABLE fdw.job_tasks (
    task_id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id              BIGINT       NOT NULL REFERENCES fdw.jobs(job_id) ON DELETE CASCADE,
    task_phase          VARCHAR(20)  NOT NULL CHECK (task_phase IN ('TCP_CHECK', 'SQL_DISCOVERY', 'DB_PROBE', 'COLLECTION')),
    id_server           INT          NOT NULL,
    ip_server           INET         NOT NULL,
    port                INT          NOT NULL,
    id_query            INT          NULL,                        -- NULL en sondas TCP_CHECK / SQL_DISCOVERY / DB_PROBE
    query_name          VARCHAR(100) NOT NULL,
    target_db_name      VARCHAR(255) NOT NULL,
    schedule_code       VARCHAR(30)  NOT NULL,
    priority            INT          NOT NULL DEFAULT 100,
    process_timeout_sec INT          NOT NULL DEFAULT 1200,       -- 0 = Ilimitado | >0 = Timeout guardián a nivel de proceso OS
    status              VARCHAR(35)  NOT NULL DEFAULT 'PENDING'
                        CHECK (status IN ('PENDING', 'RUNNING', 'SUCCESS', 'FAILED', 'TIMED_OUT', 'SKIPPED_TIME_LIMIT', 'ABORTED_BY_CUTOFF', 'ABORTED_ORPHAN')),
    child_pid           INT          NULL,
    child_cookie        BIGINT       NULL,
    started_at          TIMESTAMPTZ  NULL,
    ended_at            TIMESTAMPTZ  NULL,
    error_log           TEXT         NULL
);

CREATE INDEX idx_fdw_job_tasks_dispatch ON fdw.job_tasks (job_id, task_phase, status, priority, task_id); 
CREATE INDEX idx_fdw_job_tasks_running_worker ON fdw.job_tasks (job_id, status, child_pid) WHERE status = 'RUNNING'; 
CREATE INDEX idx_fdw_job_tasks_server_active ON fdw.job_tasks (job_id, id_server) WHERE status = 'RUNNING';
COMMENT ON TABLE fdw.job_tasks IS 'Cola transaccional y bitácora forense de cada worker pg_background con control de timeout por proceso OS.';



CREATE TABLE IF NOT EXISTS fdw.log_snapshot_consolidation (
    consolidation_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id           BIGINT       NOT NULL REFERENCES fdw.jobs(job_id) ON DELETE CASCADE,
    id_target_table  INT          NOT NULL REFERENCES fdw.cat_target_tables(id_target_table) ON DELETE RESTRICT,
    target_schema    VARCHAR(100) NOT NULL,
    target_table     VARCHAR(100) NOT NULL,
    hist_table       VARCHAR(100) NOT NULL,
    table_seq        INT          NOT NULL DEFAULT 1,
    total_tables     INT          NOT NULL DEFAULT 1,
    current_stage    VARCHAR(35)  NOT NULL DEFAULT 'PENDING'
                     CHECK (current_stage IN (
                         'PENDING',
                         'BUILDING_STAGE_NEW',
                         'BUILDING_STAGE_KEPT',
                         'SWAPPING_TRUNCATE',
                         'ANALYZING',
                         'COMPLETED',
                         'FAILED'
                     )),
    ok_servers_cnt   INT          NOT NULL DEFAULT 0,
    rows_new         BIGINT       NOT NULL DEFAULT 0,
    rows_kept        BIGINT       NOT NULL DEFAULT 0,
    started_at       TIMESTAMPTZ  NULL,
    stage_updated_at TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    ended_at         TIMESTAMPTZ  NULL,
    error_msg        TEXT         NULL,
    UNIQUE (job_id, id_target_table)
);

CREATE INDEX IF NOT EXISTS idx_fdw_log_snapshot_job_lookup ON fdw.log_snapshot_consolidation (job_id, table_seq ASC);
COMMENT ON TABLE fdw.log_snapshot_consolidation IS 'Bitácora granular con seguimiento por etapa en tiempo real (COMMIT intermedio) para la consolidación local de tablas vigentes.';


-- =========================================================================================
-- 3.2 VISTA DE PROGRESO EN VIVO DE CONSOLIDACIÓN DE SNAPSHOTS: fdw.vw_snapshot_progress
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_snapshot_progress AS
WITH job_snap_summary AS (
    SELECT
        l.job_id,
        COUNT(*)                                                                  AS total_tables,
        COUNT(*) FILTER (WHERE l.current_stage = 'COMPLETED')                     AS completed_tables,
        COUNT(*) FILTER (WHERE l.current_stage = 'FAILED')                        AS failed_tables,
        COUNT(*) FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_tables,
        MAX(l.target_schema || '.' || l.target_table)
            FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_table_name,
        MAX(l.current_stage)
            FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_stage,
        MIN(l.started_at)                                                         AS snap_started_at,
        MAX(l.ended_at)                                                           AS snap_ended_at,
        SUM(
            CASE l.current_stage
                WHEN 'PENDING'             THEN 0.00
                WHEN 'BUILDING_STAGE_NEW'  THEN 0.25
                WHEN 'BUILDING_STAGE_KEPT' THEN 0.55
                WHEN 'SWAPPING_TRUNCATE'   THEN 0.80
                WHEN 'ANALYZING'           THEN 0.92
                WHEN 'COMPLETED'           THEN 1.00
                WHEN 'FAILED'              THEN 1.00
                ELSE 0.00
            END
        )                                                                         AS weighted_units
    FROM fdw.log_snapshot_consolidation l
    GROUP BY l.job_id
)
SELECT
    l.consolidation_id,
    l.job_id,
    j.status                                                                      AS job_status,
    l.table_seq || ' / ' || l.total_tables                                        AS tabla_progreso,
    l.target_schema || '.' || l.target_table                                      AS tabla_vigente,
    l.target_schema || '.' || l.hist_table                                        AS tabla_historica,
    l.current_stage                                                               AS etapa_actual,
    CASE l.current_stage
        WHEN 'PENDING'             THEN 0.00
        WHEN 'BUILDING_STAGE_NEW'  THEN 25.00
        WHEN 'BUILDING_STAGE_KEPT' THEN 55.00
        WHEN 'SWAPPING_TRUNCATE'   THEN 80.00
        WHEN 'ANALYZING'           THEN 92.00
        WHEN 'COMPLETED'           THEN 100.00
        WHEN 'FAILED'              THEN 100.00
        ELSE 0.00
    END                                                                           AS tabla_pct,
    ROUND((s.weighted_units / GREATEST(s.total_tables, 1)::NUMERIC) * 100.0, 2)   AS job_snapshot_pct,
    l.ok_servers_cnt                                                              AS servidores_actualizados,
    l.rows_new                                                                    AS filas_nuevas_hoy,
    l.rows_kept                                                                   AS filas_conservadas_previas,
    ROUND(
        EXTRACT(EPOCH FROM (COALESCE(l.ended_at, clock_timestamp()) - COALESCE(l.started_at, l.stage_updated_at)))::NUMERIC,
        2
    )                                                                             AS duracion_tabla_sec,
    CASE
        WHEN s.completed_tables = 0 OR s.snap_started_at IS NULL THEN NULL
        WHEN (s.completed_tables + s.failed_tables) >= s.total_tables THEN 0.0
        ELSE ROUND(
            (
                EXTRACT(EPOCH FROM (clock_timestamp() - s.snap_started_at))::NUMERIC
                / GREATEST(s.completed_tables, 1)::NUMERIC
            ) * (s.total_tables - s.completed_tables - s.failed_tables)::NUMERIC,
            1
        )
    END                                                                           AS est_remaining_sec,
    l.started_at,
    l.stage_updated_at,
    l.ended_at,
    l.error_msg
FROM fdw.log_snapshot_consolidation l
JOIN fdw.jobs j             ON j.job_id = l.job_id
JOIN job_snap_summary s     ON s.job_id = l.job_id
ORDER BY l.job_id DESC, l.table_seq ASC;

COMMENT ON VIEW fdw.vw_snapshot_progress
IS 'Monitoreo en vivo de avance por tabla y porcentaje ponderado por etapa durante fdw.sp_consolidate_current_snapshots.';

-- =========================================================================================
-- 3. VISTA OPERATIVA DE MONITOREO DE WORKERS EN VIVO: fdw.vw_job_tasks
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_job_tasks AS
SELECT t.task_id,
       t.job_id,
       j.run_date,
       j.status                                                                                       AS job_status,
       t.task_phase,
       t.id_server,
       t.ip_server,
       t.port,
       d.name                                                                                         AS dbms_name,
       t.id_query,
       t.query_name,
       q.lvl_exec,
       t.target_db_name,
       t.schedule_code,
       t.priority,
       t.process_timeout_sec,
       t.status                                                                                       AS task_status,
       t.child_pid,
       t.child_cookie,
       round(EXTRACT(EPOCH FROM (COALESCE(t.ended_at, clock_timestamp()) - t.started_at))::NUMERIC, 3) AS duration_sec,
       t.started_at,
       t.ended_at,
       t.error_log
FROM fdw.job_tasks t
JOIN fdw.jobs j             ON j.job_id   = t.job_id
LEFT JOIN fdw.cat_queries q ON q.id_query = t.id_query
LEFT JOIN fdw.cat_dbms d    ON d.id_dbms  = q.id_dbms;

 

CREATE OR REPLACE VIEW fdw.vw_jobs_progress AS
WITH target_universe AS (
    SELECT
        j.job_id,
        COUNT(s.id_server) AS expected_servers
    FROM fdw.jobs j
    LEFT JOIN fdw.cat_servers s
      ON j.job_type = 'DISCOVERY_PIPELINE'
     AND s.is_active = TRUE
     AND EXISTS (
         SELECT 1 FROM fdw.cat_dbms d
         WHERE d.id_dbms = s.id_dbms AND d.is_supported = TRUE
     )
     AND (
         COALESCE(j.execution_params -> 'server_ids', j.execution_params -> 'server_ids_filter') IS NULL
         OR jsonb_typeof(COALESCE(j.execution_params -> 'server_ids', j.execution_params -> 'server_ids_filter')) = 'null'
         OR s.id_server = ANY (
             ARRAY(
                 SELECT jsonb_array_elements_text(
                     COALESCE(j.execution_params -> 'server_ids', j.execution_params -> 'server_ids_filter')
                 )::INT
             )
         )
     )
     AND (
         NULLIF(COALESCE(j.execution_params ->> 'environment', j.execution_params ->> 'environment_filter'), '') IS NULL
         OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(
             COALESCE(j.execution_params ->> 'environment', j.execution_params ->> 'environment_filter')
         ))
     )
    GROUP BY j.job_id
),
task_metrics AS (
    SELECT
        t.job_id,
        COALESCE(
            MAX(t.task_phase) FILTER (WHERE t.status IN ('RUNNING', 'PENDING')),
            MAX(t.task_phase)
        ) AS current_phase,
        COUNT(*)                                                                  AS enqueued_tasks,
        COUNT(*) FILTER (WHERE t.status = 'RUNNING')                              AS running_workers,
        COUNT(*) FILTER (WHERE t.status = 'PENDING')                              AS pending_tasks,
        COUNT(*) FILTER (WHERE t.status = 'SUCCESS')                              AS ok_tasks,
        COUNT(*) FILTER (WHERE t.status IN ('FAILED', 'TIMED_OUT', 'ABORTED_ORPHAN', 'ABORTED_BY_CUTOFF', 'SKIPPED_TIME_LIMIT')) AS failed_tasks,
        COUNT(*) FILTER (WHERE t.task_phase = 'TCP_CHECK'     AND t.status NOT IN ('PENDING', 'RUNNING')) AS tcp_done,
        COUNT(*) FILTER (WHERE t.task_phase = 'TCP_CHECK'     AND t.status = 'SUCCESS')                    AS tcp_ok,
        COUNT(*) FILTER (WHERE t.task_phase = 'SQL_DISCOVERY' AND t.status NOT IN ('PENDING', 'RUNNING')) AS sql_done,
        COUNT(*) FILTER (WHERE t.task_phase = 'SQL_DISCOVERY' AND t.status = 'SUCCESS')                    AS sql_ok,
        COUNT(*) FILTER (WHERE t.task_phase = 'DB_PROBE')                                                  AS db_enqueued,
        COUNT(*) FILTER (WHERE t.task_phase = 'DB_PROBE'      AND t.status NOT IN ('PENDING', 'RUNNING')) AS db_done
    FROM fdw.job_tasks t
    GROUP BY t.job_id
),
snapshot_metrics AS (
    SELECT
        l.job_id,
        COUNT(*)                                                                  AS snap_total_tables,
        COUNT(*) FILTER (WHERE l.current_stage IN ('COMPLETED', 'FAILED'))        AS snap_done_tables,
        MAX(l.target_schema || '.' || l.target_table || ' (' || l.current_stage || ')')
            FILTER (WHERE l.current_stage NOT IN ('COMPLETED', 'FAILED', 'PENDING')) AS active_snap_detail,
        SUM(
            CASE l.current_stage
                WHEN 'PENDING'             THEN 0.00
                WHEN 'BUILDING_STAGE_NEW'  THEN 0.25
                WHEN 'BUILDING_STAGE_KEPT' THEN 0.55
                WHEN 'SWAPPING_TRUNCATE'   THEN 0.80
                WHEN 'ANALYZING'           THEN 0.92
                WHEN 'COMPLETED'           THEN 1.00
                WHEN 'FAILED'              THEN 1.00
                ELSE 0.00
            END
        )                                                                         AS snap_weighted_units
    FROM fdw.log_snapshot_consolidation l
    GROUP BY l.job_id
)
SELECT
    j.job_id,
    j.job_type,
    j.status,
    CASE
        WHEN j.status = 'RUNNING'
             AND j.job_type <> 'DISCOVERY_PIPELINE'
             AND COALESCE(tm.running_workers, 0) = 0
             AND COALESCE(tm.pending_tasks, 0) = 0
             AND COALESCE(tm.ok_tasks, 0) > 0
             AND COALESCE((j.execution_params ->> 'consolidate_snapshots')::BOOLEAN, TRUE) = TRUE
            THEN COALESCE('SNAPSHOT_CONSOLIDATION: ' || sm.active_snap_detail, 'SNAPSHOT_CONSOLIDATION')
        ELSE COALESCE(tm.current_phase, 'INITIALIZING')
    END AS current_phase,
    CASE
        WHEN j.status IN ('COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN')
            THEN 100.00
        WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN
            ROUND(
                CASE
                    WHEN GREATEST(COALESCE(tu.expected_servers, 0), COALESCE(tm.enqueued_tasks, 0), 1) = 0 THEN 0.00
                    WHEN COALESCE((j.execution_params ->> 'run_tcp_check')::BOOLEAN, TRUE) = FALSE THEN
                        (
                            (LEAST(COALESCE(tm.sql_done, 0)::NUMERIC / GREATEST(COALESCE(tu.expected_servers, 1), 1), 1.0) * 40.0)
                            +
                            (
                                CASE
                                    WHEN COALESCE(tm.sql_done, 0) < GREATEST(COALESCE(tu.expected_servers, 1), 1) THEN 0.0
                                    WHEN COALESCE(tm.sql_ok, 0) = 0 THEN 60.0
                                    WHEN COALESCE(tm.db_enqueued, 0) = 0 THEN 0.0
                                    ELSE (COALESCE(tm.db_done, 0)::NUMERIC / tm.db_enqueued::NUMERIC) * 60.0
                                END
                            )
                        )
                    ELSE
                        (
                            (LEAST(COALESCE(tm.tcp_done, 0)::NUMERIC / GREATEST(COALESCE(tu.expected_servers, 1), 1), 1.0) * 20.0)
                            +
                            (
                                CASE
                                    WHEN COALESCE(tm.tcp_done, 0) < GREATEST(COALESCE(tu.expected_servers, 1), 1) THEN 0.0
                                    WHEN COALESCE(tm.tcp_ok, 0) = 0 THEN 30.0
                                    ELSE LEAST(COALESCE(tm.sql_done, 0)::NUMERIC / tm.tcp_ok::NUMERIC, 1.0) * 30.0
                                END
                            )
                            +
                            (
                                CASE
                                    WHEN COALESCE(tm.tcp_done, 0) < GREATEST(COALESCE(tu.expected_servers, 1), 1) THEN 0.0
                                    WHEN COALESCE(tm.tcp_ok, 0) > 0 AND COALESCE(tm.sql_done, 0) < tm.tcp_ok THEN 0.0
                                    WHEN COALESCE(tm.sql_ok, 0) = 0 THEN 50.0
                                    WHEN COALESCE(tm.db_enqueued, 0) = 0 THEN 0.0
                                    ELSE (COALESCE(tm.db_done, 0)::NUMERIC / tm.db_enqueued::NUMERIC) * 50.0
                                END
                            )
                        )
                END,
                2
            )
        ELSE
            ROUND(
                CASE
                    WHEN COALESCE(tm.enqueued_tasks, 0) = 0 THEN 0.00
                    ELSE ((COALESCE(tm.ok_tasks, 0) + COALESCE(tm.failed_tasks, 0))::NUMERIC / tm.enqueued_tasks::NUMERIC) * 100.0
                END,
                2
            )
    END AS collection_pct,
    CASE
        WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN NULL
        WHEN COALESCE((j.execution_params ->> 'consolidate_snapshots')::BOOLEAN, TRUE) = FALSE THEN NULL
        WHEN COALESCE(sm.snap_total_tables, 0) = 0 THEN
            CASE WHEN j.status IN ('COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN') THEN 100.00 ELSE NULL END
        WHEN j.status IN ('COMPLETED', 'COMPLETED_WITH_ERRORS', 'COMPLETED_WITH_CUTOFF', 'ABORTED_ORPHAN') THEN 100.00
        ELSE ROUND((COALESCE(sm.snap_weighted_units, 0)::NUMERIC / sm.snap_total_tables::NUMERIC) * 100.0, 2)
    END AS snapshot_pct,
    CASE WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN tu.expected_servers ELSE tm.enqueued_tasks END AS target_scope,
    COALESCE(tm.enqueued_tasks, 0)  AS enqueued_tasks,
    COALESCE(tm.running_workers, 0) AS running_workers,
    COALESCE(tm.pending_tasks, 0)   AS pending_tasks,
    COALESCE(tm.ok_tasks, 0)        AS ok_tasks,
    COALESCE(tm.failed_tasks, 0)    AS failed_tasks,
    ROUND(EXTRACT(EPOCH FROM (COALESCE(j.ended_at, clock_timestamp()) - j.started_at))::NUMERIC, 2) AS elapsed_sec,
    CASE
        WHEN j.status <> 'RUNNING' OR (COALESCE(tm.ok_tasks, 0) + COALESCE(tm.failed_tasks, 0)) = 0 THEN NULL
        WHEN j.job_type = 'DISCOVERY_PIPELINE' THEN NULL
        WHEN COALESCE(tm.pending_tasks, 0) = 0 AND COALESCE(tm.running_workers, 0) = 0 THEN NULL
        ELSE ROUND(
            (
                EXTRACT(EPOCH FROM (clock_timestamp() - j.started_at))::NUMERIC
                / (COALESCE(tm.ok_tasks, 0) + COALESCE(tm.failed_tasks, 0))::NUMERIC
            ) * COALESCE(tm.pending_tasks, 0)::NUMERIC,
            1
        )
    END AS est_remaining_sec,
    j.execution_params,
    j.started_at,
    j.ended_at
FROM fdw.jobs j
LEFT JOIN target_universe tu  ON tu.job_id = j.job_id
LEFT JOIN task_metrics tm     ON tm.job_id = j.job_id
LEFT JOIN snapshot_metrics sm ON sm.job_id = j.job_id;


-- =========================================================================================
-- VISTA OPERATIVA DE HILOS pg_background ACTIVOS EN VIVO: fdw.vw_active_workers
-- =========================================================================================
CREATE OR REPLACE VIEW fdw.vw_active_workers AS
SELECT
    a.pid                                                                                    AS worker_pid,
    t.job_id,
    t.task_id,
    t.task_phase                                                                             AS fase,
    d.name                                                                                   AS motor,
    host(t.ip_server) || ':' || t.port                                                       AS servidor_remoto,
    COALESCE(s.custom_params ->> 'hostname', '-')                                            AS hostname,
    t.target_db_name                                                                         AS bd_destino,
    t.query_name                                                                             AS consulta,
    a.state                                                                                  AS estado_pg,
    COALESCE(a.wait_event_type || ':' || a.wait_event, 'CPU_ACTIVE')                         AS evento_espera,
    round(EXTRACT(EPOCH FROM (clock_timestamp() - a.query_start))::NUMERIC, 2)               AS segs_ejecucion,
    t.process_timeout_sec                                                                    AS timeout_max_sec,
    GREATEST(
        t.process_timeout_sec - round(EXTRACT(EPOCH FROM (clock_timestamp() - a.query_start))::NUMERIC, 0),
        0
    )                                                                                        AS segs_restantes_timeout,
    left(regexp_replace(COALESCE(a.query, ''), '\s+', ' ', 'g'), 110)                        AS sentencia_worker
FROM pg_catalog.pg_stat_activity a
LEFT JOIN fdw.job_tasks t   ON t.child_pid = a.pid AND t.status = 'RUNNING'
LEFT JOIN fdw.cat_servers s ON s.id_server = t.id_server
LEFT JOIN fdw.cat_dbms d    ON d.id_dbms   = s.id_dbms
WHERE a.backend_type = 'pg_background'
ORDER BY segs_ejecucion DESC NULLS LAST, a.pid ASC;

COMMENT ON VIEW fdw.vw_active_workers
IS 'Monitoreo en tiempo real de procesos bgworker pg_background activos cruzados con fdw.job_tasks y tiempos restantes de timeout.';

REVOKE ALL ON TABLE fdw.vw_active_workers FROM PUBLIC;

 
/* =========================================================================================
   NOMBRE      : fdw.sp_worker_tcp_probe
   ¿QUÉ HACE?  : Trabajador individual (worker) que prueba si un servidor específico tiene su
                 puerto de red abierto (TCP) y guarda el resultado en fdw.cat_server_health.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); inserta el resultado (tcp_ok = 1 o 0
                 y latencia) en fdw.cat_server_health.
   FUNCIONAMIENTO:
                 Busca la IP y puerto del servidor en fdw.cat_servers, ejecuta fdw.pg_tcpcheck
                 con el tiempo límite indicado y registra si hubo respuesta TCP.

   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor a probar en fdw.cat_servers.

   - p_timeout (INT | Default: 2):
       Tiempo máximo de espera en segundos para la prueba TCP.

   - p_task_id (BIGINT | Default: NULL):
       ID de la tarea en fdw.job_tasks que lanzó este worker.
========================================================================================= */

-- 4.1 Sonda TCP individual (1 worker = 1 servidor) -> Guarda en fdw.cat_server_health
CREATE OR REPLACE PROCEDURE fdw.sp_worker_tcp_probe(
    IN p_id_server INT,
    IN p_timeout   INT    DEFAULT 2,
    IN p_task_id   BIGINT DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv       RECORD;
    v_res       RECORD;
BEGIN
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    SELECT s.id_server, s.ip_server, host(s.ip_server) AS ip_text, s.port, upper(d.name) AS dbms_name
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT status_connect, latency_ms
    INTO v_res
    FROM fdw.pg_tcpcheck(format('%s:%s', v_srv.ip_text, v_srv.port), v_srv.port, p_timeout, 'error')
    LIMIT 1;

    INSERT INTO fdw.cat_server_health (
        task_id, id_server, ip_server, port, dbms_name,
        tcp_ok, sql_ok, tcp_latency_ms, sql_latency_ms, error_msg
    ) VALUES (
        p_task_id, v_srv.id_server, v_srv.ip_server, v_srv.port, v_srv.dbms_name,
        CASE WHEN COALESCE(v_res.status_connect, FALSE) THEN 1 ELSE 0 END,
        0,
        v_res.latency_ms,
        NULL,
        CASE WHEN COALESCE(v_res.status_connect, FALSE) THEN NULL
             ELSE format('TCP timeout/refused hacia %s:%s (%ss)', v_srv.ip_text, v_srv.port, p_timeout)
        END
    );
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_tcp_probe(INT, INT, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_worker_tcp_probe(INT, INT, BIGINT) IS
'¿QUÉ HACE?: Worker que prueba el alcance de red TCP de un servidor y registra su estado en fdw.cat_server_health.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); inserta el resultado TCP en fdw.cat_server_health.
FUNCIONAMIENTO: Obtiene IP:puerto de cat_servers, ejecuta fdw.pg_tcpcheck y guarda tcp_ok (1/0) y latencia.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_timeout (INT, default 2): Segundos máximos de espera para la prueba TCP.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks.';


/* =========================================================================================
   NOMBRE      : fdw.sp_worker_sql_discovery
   ¿QUÉ HACE?  : Trabajador individual (worker) que valida el acceso SQL a un servidor remoto,
                 descubre su versión exacta y extrae la lista de todas sus bases de datos activas.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); guarda la versión en fdw.cat_versions,
                 las bases de datos en fdw.cat_databases y actualiza sql_ok = 1 o 0 en
                 fdw.cat_server_health.
   FUNCIONAMIENTO:
                 Ejecuta secuencialmente las consultas 'cat_versions' y 'cat_databases' mediante
                 sp_execute_remote_query y actualiza el registro de salud del servidor en el job.

   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor a descubrir en fdw.cat_servers.

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra de bóveda. Si es NULL, hereda la variable de sesión SET fdw.vault_key.

   - p_task_id (BIGINT | Default: NULL):
       ID de la tarea en fdw.job_tasks que lanzó este worker.
========================================================================================= */

CREATE OR REPLACE PROCEDURE fdw.sp_worker_sql_discovery(
    IN p_id_server INT,
    IN p_vault_key TEXT   DEFAULT NULL,
    IN p_task_id   BIGINT DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv           RECORD;
    v_qry_ver_id    INT;
    v_qry_dbs_id    INT;
    v_t0            TIMESTAMPTZ := clock_timestamp();
    v_ver_ok        BOOLEAN := FALSE;
    v_dbs_ok        BOOLEAN := FALSE;
    v_err_msg       TEXT;
    v_latency_ms    NUMERIC(10,2);
    v_health_id     BIGINT;
    v_curr_job_id   BIGINT;
    v_detected_ver  VARCHAR(50);
BEGIN
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);

    SELECT s.id_server, s.ip_server, s.port, upper(d.name) AS dbms_name, s.id_dbms
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT id_query INTO v_qry_ver_id
    FROM fdw.cat_queries
    WHERE id_dbms = v_srv.id_dbms AND query_name = 'cat_versions' AND is_active = TRUE
    LIMIT 1;

    SELECT id_query INTO v_qry_dbs_id
    FROM fdw.cat_queries
    WHERE id_dbms = v_srv.id_dbms AND query_name = 'cat_databases' AND is_active = TRUE
    LIMIT 1;

    -- Paso 1: Ejecutar cat_versions (valida credenciales, permisos y extrae versión)
    IF v_qry_ver_id IS NOT NULL THEN
        CALL fdw.sp_execute_remote_query(v_srv.id_server, v_qry_ver_id, NULL, p_vault_key, FALSE, p_task_id);

        SELECT (status = 'OK'), error_msg
        INTO v_ver_ok, v_err_msg
        FROM fdw.log_exec_query
        WHERE task_id = p_task_id AND id_query = v_qry_ver_id
        ORDER BY id DESC LIMIT 1;

        -- Sincronizar versión descubierta hacia fdw.cat_servers.server_version
        IF COALESCE(v_ver_ok, FALSE) THEN
            SELECT NULLIF(substring(v.version FROM '([0-9]+(?:\.[0-9]+)*)'), '')
            INTO v_detected_ver
            FROM fdw.cat_versions v
            WHERE v.ip_server = v_srv.ip_server
              AND v.port      = v_srv.port
            ORDER BY v.date_insert DESC
            LIMIT 1;

            IF v_detected_ver IS NOT NULL THEN
                UPDATE fdw.cat_servers
                SET server_version = v_detected_ver
                WHERE id_server = v_srv.id_server
                  AND server_version IS DISTINCT FROM v_detected_ver;
            END IF;
        END IF;
    ELSE
        v_err_msg := 'Query cat_versions no configurada en fdw.cat_queries.';
    END IF;

    -- Paso 2: Si cat_versions pasó, extraer cat_databases inmediatamente en el mismo worker
    IF COALESCE(v_ver_ok, FALSE) THEN
        IF v_qry_dbs_id IS NOT NULL THEN
            CALL fdw.sp_execute_remote_query(v_srv.id_server, v_qry_dbs_id, NULL, p_vault_key, FALSE, p_task_id);

            SELECT (status = 'OK'), error_msg
            INTO v_dbs_ok, v_err_msg
            FROM fdw.log_exec_query
            WHERE task_id = p_task_id AND id_query = v_qry_dbs_id
            ORDER BY id DESC LIMIT 1;
        ELSE
            v_err_msg := 'Query cat_databases no configurada en fdw.cat_queries.';
        END IF;
    END IF;

    v_latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

    -- Localizar si existió registro de TCP_CHECK dentro del mismo job_id
    SELECT job_id INTO v_curr_job_id
    FROM fdw.job_tasks
    WHERE task_id = p_task_id;

    SELECT sh.id INTO v_health_id
    FROM fdw.cat_server_health sh
    JOIN fdw.job_tasks jt ON jt.task_id = sh.task_id
    WHERE jt.job_id    = v_curr_job_id
      AND sh.id_server = v_srv.id_server
    ORDER BY sh.id DESC
    LIMIT 1
    FOR UPDATE OF sh;

    IF v_health_id IS NOT NULL THEN
        UPDATE fdw.cat_server_health
        SET task_id        = p_task_id,
            sql_ok         = CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN 1 ELSE 0 END,
            sql_latency_ms = v_latency_ms,
            error_msg      = CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN NULL ELSE COALESCE(v_err_msg, 'Fallo en SQL Discovery') END,
            date_insert    = clock_timestamp()
        WHERE id = v_health_id;
    ELSE
        -- Modo Cloud / Sin TCP_CHECK: registra la salud directa (tcp_ok = 1 si respondió SQL, tcp_latency_ms = NULL)
        INSERT INTO fdw.cat_server_health (
            task_id, id_server, ip_server, port, dbms_name,
            tcp_ok, sql_ok, tcp_latency_ms, sql_latency_ms, error_msg
        ) VALUES (
            p_task_id,
            v_srv.id_server,
            v_srv.ip_server,
            v_srv.port,
            v_srv.dbms_name,
            CASE WHEN COALESCE(v_ver_ok, FALSE) THEN 1 ELSE 0 END,
            CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN 1 ELSE 0 END,
            NULL,
            v_latency_ms,
            CASE WHEN COALESCE(v_ver_ok, FALSE) AND COALESCE(v_dbs_ok, FALSE) THEN NULL ELSE COALESCE(v_err_msg, 'Fallo en SQL Discovery (Modo sin TCP_CHECK)') END
        );
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_sql_discovery(INT, TEXT, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_worker_sql_discovery(INT, TEXT, BIGINT) IS
'¿QUÉ HACE?: Worker que valida credenciales SQL, descubre la versión del motor y extrae las bases de datos de un servidor.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); llena cat_versions, cat_databases y actualiza sql_ok en fdw.cat_server_health.
FUNCIONAMIENTO: Ejecuta las queries cat_versions y cat_databases vía sp_execute_remote_query y registra la salud SQL del servidor.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL hereda SET fdw.vault_key.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks.';



/* =========================================================================================
   NOMBRE      : fdw.sp_worker_db_probe
   ¿QUÉ HACE?  : Trabajador individual (worker) que entra a una base de datos específica de un
                 servidor y ejecuta un SELECT 1 para confirmar que está accesible y en línea.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); inserta el resultado (is_reachable = 1
                 o 0, latencia y mensaje de error si falló) en fdw.cat_db_health.
   FUNCIONAMIENTO:
                 Descifra la contraseña en RAM, abre una conexión ligera (dblink en PostgreSQL o
                 servidor temporal tds_fdw en SQL Server), ejecuta SELECT 1 con timeout estricto,
                 limpia los objetos temporales y registra el estado en fdw.cat_db_health.

   PARÁMETROS  :
   - p_id_server (INT | Obligatorio):
       ID del servidor en fdw.cat_servers.

   - p_db_name (VARCHAR | Obligatorio):
       Nombre de la base de datos específica que se va a probar.

   - p_timeout (INT | Default: 2):
       Tiempo máximo en segundos permitido para conectar y responder el SELECT 1.

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra de bóveda. Si es NULL, hereda SET fdw.vault_key.

   - p_task_id (BIGINT | Default: NULL):
       ID de la tarea en fdw.job_tasks que lanzó este worker.
========================================================================================= */

CREATE OR REPLACE PROCEDURE fdw.sp_worker_db_probe(
    IN p_id_server INT,
    IN p_db_name   VARCHAR,
    IN p_timeout   INT     DEFAULT 2,
    IN p_vault_key TEXT    DEFAULT NULL,
    IN p_task_id   BIGINT  DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_srv            RECORD;
    v_vault_key      TEXT;
    v_plain_password TEXT;
    v_app_name       TEXT;
    v_sslmode        TEXT;
    v_tds_version    TEXT;
    v_user_mapping   TEXT;
    v_conninfo       TEXT;
    v_srv_md5        TEXT;
    v_ftbl_md5       TEXT;
    v_t0             TIMESTAMPTZ := clock_timestamp();
    v_ok             SMALLINT := 0;
    v_err_msg        TEXT := NULL;
    v_latency_ms     NUMERIC(10,2);
BEGIN
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', true);
    -- Silenciar NOTICE internos de tds_fdw y DROP IF EXISTS en workers de prueba
    PERFORM pg_catalog.set_config('client_min_messages', 'warning', true);
    PERFORM pg_catalog.set_config('log_statement', 'none', true);
    PERFORM pg_catalog.set_config('log_min_duration_statement', '-1', true);


    SELECT s.id_server, s.ip_server, host(s.ip_server) AS ip_text, s.port,
           upper(d.name) AS dbms_name, s.custom_params,
           l.auth_user, l.auth_password
    INTO v_srv
    FROM fdw.cat_servers s
    JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
    JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
    WHERE s.id_server = p_id_server;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    v_vault_key      := COALESCE(NULLIF(p_vault_key, ''), NULLIF(current_setting('fdw.vault_key', true), ''));
    v_plain_password := fdw.pgp_sym_decrypt(v_srv.auth_password, v_vault_key);

    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'application_name'), 'SQLMeta Tracker') INTO v_app_name;
    SELECT COALESCE(v_srv.custom_params ->> 'sslmode', (SELECT value FROM fdw.config WHERE name = 'default_sslmode'), 'prefer') INTO v_sslmode;
    SELECT COALESCE(v_srv.custom_params ->> 'tds_version', (SELECT value FROM fdw.config WHERE name = 'tds_version'), '7.4') INTO v_tds_version;
    SELECT COALESCE((SELECT value FROM fdw.config WHERE name = 'user_mapping_tds_fdw'), 'postgres') INTO v_user_mapping;

    BEGIN
        IF v_srv.dbms_name = 'POSTGRESQL' THEN
            v_conninfo := format(
                'application_name=%s dbname=%s port=%s host=%s user=%s password=%s sslmode=%s connect_timeout=%s',
                fdw.fn_escape_conninfo_val(v_app_name), fdw.fn_escape_conninfo_val(p_db_name), v_srv.port,
                fdw.fn_escape_conninfo_val(v_srv.ip_text), fdw.fn_escape_conninfo_val(v_srv.auth_user),
                fdw.fn_escape_conninfo_val(v_plain_password), fdw.fn_escape_conninfo_val(v_sslmode), p_timeout
            );

            PERFORM 1 FROM fdw.dblink(v_conninfo, format('SET statement_timeout = %s; SELECT 1;', p_timeout * 1000)) AS t(ok INT);
            v_ok := 1;
        ELSIF v_srv.dbms_name = 'SQLSERVER' THEN
            v_srv_md5  := md5(format('PRB_S|%s|%s|%s|%s', v_srv.id_server, p_db_name, pg_backend_pid(), random()));
            v_ftbl_md5 := md5(format('PRB_T|%s|%s|%s|%s', v_srv.id_server, p_db_name, pg_backend_pid(), random()));

            EXECUTE format(
                'CREATE SERVER %I FOREIGN DATA WRAPPER tds_fdw OPTIONS (servername %L, port %L, database %L, tds_version %L, character_set ''UTF-8'');',
                v_srv_md5, v_srv.ip_text, v_srv.port::TEXT, p_db_name, v_tds_version
            );
            EXECUTE format(
                'CREATE USER MAPPING FOR %I SERVER %I OPTIONS (username %L, password %L);',
                v_user_mapping, v_srv_md5, v_srv.auth_user, v_plain_password
            );
            EXECUTE format(
                'CREATE FOREIGN TABLE "fdw".%I (ok INT) SERVER %I OPTIONS (row_estimate_method ''execute'', query ''SELECT 1 AS ok'');',
                v_ftbl_md5, v_srv_md5
            );

            EXECUTE format('SELECT ok FROM "fdw".%I LIMIT 1;', v_ftbl_md5);
            v_ok := 1;

            -- CASCADE limpia tabla foránea y user mapping atómicamente en un solo paso
            EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5);
        END IF;
    EXCEPTION WHEN OTHERS THEN
        v_ok      := 0;
        v_err_msg := SQLERRM;
        IF v_srv.dbms_name = 'SQLSERVER' AND v_srv_md5 IS NOT NULL THEN
            BEGIN EXECUTE format('DROP SERVER IF EXISTS %I CASCADE;', v_srv_md5); EXCEPTION WHEN OTHERS THEN NULL; END;
        END IF;
    END;

    v_latency_ms := round(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0))::NUMERIC * 1000.0, 2);

    INSERT INTO fdw.cat_db_health (
        task_id, id_server, ip_server, port, db_name, is_reachable, latency_ms, error_msg
    ) VALUES (
        p_task_id, v_srv.id_server, v_srv.ip_server, v_srv.port, p_db_name, v_ok, v_latency_ms, v_err_msg
    );
END;
$$;


REVOKE EXECUTE ON PROCEDURE fdw.sp_worker_db_probe(INT, VARCHAR, INT, TEXT, BIGINT) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_worker_db_probe(INT, VARCHAR, INT, TEXT, BIGINT) IS
'¿QUÉ HACE?: Worker que prueba la conectividad individual (SELECT 1) contra una base de datos específica de un servidor.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); registra is_reachable (1/0) y latencia en fdw.cat_db_health.
FUNCIONAMIENTO: Abre una conexión rápida por dblink o tds_fdw, ejecuta SELECT 1 con timeout y limpia objetos efímeros.
PARÁMETROS:
- p_id_server (INT, obligatorio): ID del servidor en fdw.cat_servers.
- p_db_name (VARCHAR, obligatorio): Nombre de la base de datos a probar.
- p_timeout (INT, default 2): Tiempo límite en segundos para la prueba.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL hereda SET fdw.vault_key.
- p_task_id (BIGINT, default NULL): ID de tarea en fdw.job_tasks.';






/* =========================================================================================
   NOMBRE      : fdw.sp_orchestrate_discovery
   ¿QUÉ HACE?  : Orquestador paralelo (multi-hilo con pg_background) que ejecuta la fase de
                 Descubrimiento y Certificación de Salud sobre todos los servidores (o un grupo
                 filtrado) antes de lanzar la recolección masiva.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); crea el registro del Job en fdw.jobs,
                 encola y ejecuta tareas en fdw.job_tasks, actualiza cat_server_health, cat_versions,
                 cat_databases y cat_db_health, e imprime el avance en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Opera como un embudo en 3 etapas (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE): si un
                 servidor falla en TCP no pasa a SQL, y si falla en SQL no pasa a DB_PROBE. Controla
                 timeouts por proceso OS, límites de hilos por servidor y horas límite (cutoff).

   PARÁMETROS  :
   - p_server_ids (INT[] | Default: NULL):
       Filtra qué servidores descubrir.
       • NULL = Todos los servidores activos.
       • ARRAY[1, 5, ...] = Solo los IDs de servidor indicados.

   - p_environment (VARCHAR | Default: NULL):
       Filtra por ambiente (ej. 'PROD', 'QA', 'LAB').
       • NULL = Todos los ambientes.

   - p_max_workers (INT | Default: NULL):
       Número máximo de procesos paralelos simultáneos (pg_background).
       • NULL = Usa hasta 15 workers (respetando global_max_workers de fdw.config).

   - p_force_rescan (BOOLEAN | Default: FALSE):
       Controla si se vuelven a escanear servidores que ya pasaron la revisión hoy.
       • FALSE = Omite servidores que ya tienen tcp_ok=1 y sql_ok=1 hoy.
       • TRUE  = Fuerza el re-escaneo completo de todos los servidores en alcance.

   - p_run_tcp_check (BOOLEAN | Default: NULL):
       Activa o apaga la fase inicial de prueba de red TCP (TCP_CHECK).
       • NULL  = Lee el valor de discovery_enable_tcp_check en fdw.config.
       • TRUE  = Ejecuta sonda TCP a nivel de S.O. (ideal para servidores On-Premise / IaaS).
       • FALSE = Omite TCP_CHECK y pasa directo a SQL (ideal para Cloud PaaS como RDS / Cloud SQL).

   - p_run_db_probe (BOOLEAN | Default: NULL):
       Activa o apaga la fase final de prueba SELECT 1 por cada base de datos (DB_PROBE).
       • NULL  = Lee el valor de discovery_enable_db_probe en fdw.config.
       • TRUE  = Prueba una por una todas las bases de datos descubiertas.
       • FALSE = Omite DB_PROBE y confía en status=1 de cat_databases (ideal para escala masiva
                 de +6,000 servidores).

   - p_cutoff_time (TIME | Default: NULL):
       Hora límite del día (ej. '06:00:00') para detener el despacho de nuevas tareas pendientes.
       • NULL = Sin límite de horario.

   - p_kill_active_on_cutoff (BOOLEAN | Default: FALSE):
       Define qué hacer con los workers que siguen corriendo si se alcanza p_cutoff_time.
       • FALSE = Deja terminar los que ya están corriendo y solo cancela los pendientes.
       • TRUE  = Cancela/termina inmediatamente también los workers activos.

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra para descifrar credenciales. Si es NULL, lee SET fdw.vault_key.

   - p_verbose (BOOLEAN | Default: FALSE):
       • TRUE  = Muestra el progreso detallado de cada fase y servidor en terminal.
       • FALSE = Ejecución silenciosa (ideal para cron / pg_cron).
========================================================================================= */


CREATE OR REPLACE PROCEDURE fdw.sp_orchestrate_discovery(
    IN p_server_ids             INT[]   DEFAULT NULL,         -- NULL = Todos los servidores activos | Ej: ARRAY[1, 5, 12]
    IN p_environment            VARCHAR DEFAULT NULL,         -- NULL = Todos los ambientes | Ej: 'PROD'
    IN p_max_workers            INT     DEFAULT NULL,         -- NULL = Default/cap en fdw.config
    IN p_force_rescan           BOOLEAN DEFAULT FALSE,        -- FALSE = Omite servidores ya certificados hoy | TRUE = Re-escanea todo
    IN p_run_tcp_check          BOOLEAN DEFAULT NULL,         -- NULL = Lee discovery_enable_tcp_check de fdw.config | FALSE = Modo Cloud/PaaS (sin S.O.)
    IN p_run_db_probe           BOOLEAN DEFAULT NULL,         -- NULL = Lee discovery_enable_db_probe de fdw.config | FALSE = Omite SELECT 1 por cada BD
    IN p_cutoff_time            TIME    DEFAULT NULL,
    IN p_kill_active_on_cutoff  BOOLEAN DEFAULT FALSE,
    IN p_vault_key              TEXT    DEFAULT NULL,
    IN p_verbose                BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_job_id                BIGINT;
    v_start_time            TIMESTAMPTZ := clock_timestamp();
    v_execution_params      JSONB;

    v_ext_version           TEXT;
    v_ext_schema            TEXT;
    v_is_v2                 BOOLEAN := FALSE;

    v_global_max_workers    INT;
    v_def_srv_workers       INT;
    v_hard_cap_srv_workers  INT;
    v_eff_max_workers       INT;
    v_max_worker_processes  INT;

    v_cfg_tcp_check         BOOLEAN;
    v_eff_run_tcp_check     BOOLEAN;
    v_cfg_db_probe          BOOLEAN;
    v_eff_run_db_probe      BOOLEAN;
    v_tcp_timeout_sec       INT;
    v_sql_timeout_sec       INT;
    v_db_timeout_sec        INT;
    v_vault_key             TEXT;
    r_cred                  RECORD;

    v_phase                 TEXT;
    v_phases_to_run         TEXT[];
    v_phase_tasks           INT := 0;
    v_total_tasks           INT := 0;
    v_success_count         INT := 0;
    v_failed_count          INT := 0;
    v_active_workers        INT := 0;
    v_pending_tasks         INT := 0;

    r_finished              RECORD;
    r_timed_out             RECORD;
    v_task_id               BIGINT;
    v_srv_id                INT;
    v_ip_text               TEXT;
    v_port                  INT;
    v_target_db             TEXT;
    v_worker_sql            TEXT;
    v_child_pid             INT;
    v_child_cookie          BIGINT;
    v_probe_ok              BOOLEAN;
    v_probe_err             TEXT;
BEGIN
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    -- 0. Pre-Flight Checks
    SELECT e.extversion, n.nspname
    INTO v_ext_version, v_ext_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_background';

    IF v_ext_version IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [INFRAESTRUCTURA]: La extensión "pg_background" no está instalada.';
    END IF;

    IF pg_catalog.split_part(v_ext_version, '.', 1)::INT >= 2 THEN
        v_is_v2 := TRUE;
    END IF;

    SELECT COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'global_max_workers'), 80),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_workers_per_server'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'hard_cap_workers_per_server'), 15),
           COALESCE((SELECT value::BOOLEAN FROM fdw.config WHERE name = 'discovery_enable_tcp_check'), TRUE),
           COALESCE((SELECT value::BOOLEAN FROM fdw.config WHERE name = 'discovery_enable_db_probe'), TRUE),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_tcp_timeout_sec'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_sql_timeout_sec'), 3),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'discovery_db_timeout_sec'), 2),
           pg_catalog.current_setting('max_worker_processes')::INT
    INTO v_global_max_workers, v_def_srv_workers, v_hard_cap_srv_workers,
         v_cfg_tcp_check, v_cfg_db_probe, v_tcp_timeout_sec, v_sql_timeout_sec, v_db_timeout_sec, v_max_worker_processes;

    v_eff_run_tcp_check := COALESCE(p_run_tcp_check, v_cfg_tcp_check, TRUE);
    v_eff_run_db_probe  := COALESCE(p_run_db_probe, v_cfg_db_probe, TRUE);
    v_eff_max_workers   := COALESCE(p_max_workers, LEAST(15, v_global_max_workers));

    IF v_eff_max_workers < 1 OR v_eff_max_workers > v_global_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [CONCURRENCIA]: Workers solicitados (%) fuera del rango [1 - %].', v_eff_max_workers, v_global_max_workers;
    END IF;

    IF v_max_worker_processes <= v_eff_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [KERNEL]: max_worker_processes (%) debe ser mayor a p_max_workers (%).', v_max_worker_processes, v_eff_max_workers;
    END IF;

    v_vault_key := COALESCE(NULLIF(p_vault_key, ''), NULLIF(pg_catalog.current_setting('fdw.vault_key', true), ''));
    IF v_vault_key IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [SEGURIDAD]: Llave de bóveda no proporcionada (p_vault_key o SET fdw.vault_key).';
    END IF;

    -- Validar solo las credenciales únicas utilizadas por los servidores activos en el alcance de esta ejecución
    FOR r_cred IN
        SELECT DISTINCT l.id_credential, l.auth_user, l.auth_password, l.is_active
        FROM fdw.cat_servers s
        JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
        JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
        WHERE s.is_active    = TRUE
          AND d.is_supported = TRUE
          AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
          AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
    LOOP
        IF NOT r_cred.is_active THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La credencial id_credential=% (%) asignada a servidores en alcance está inactiva.',
                r_cred.id_credential, r_cred.auth_user;
        END IF;

        BEGIN
            PERFORM fdw.pgp_sym_decrypt(r_cred.auth_password, v_vault_key);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La llave proporcionada no pudo descifrar id_credential=% (%): %',
                r_cred.id_credential, r_cred.auth_user, SQLERRM;
        END;
    END LOOP;

    -- Propagar llave en GUC de sesión padre para que pg_background la herede en sentencia única CALL
    PERFORM pg_catalog.set_config('fdw.vault_key', v_vault_key, false);

    -- Definir pipeline dinámico según modo On-Premise/Cloud (TCP) y alcance de sondas BD (DB_PROBE)
    IF v_eff_run_tcp_check AND v_eff_run_db_probe THEN
        v_phases_to_run := ARRAY['TCP_CHECK', 'SQL_DISCOVERY', 'DB_PROBE'];
    ELSIF v_eff_run_tcp_check AND NOT v_eff_run_db_probe THEN
        v_phases_to_run := ARRAY['TCP_CHECK', 'SQL_DISCOVERY'];
    ELSIF NOT v_eff_run_tcp_check AND v_eff_run_db_probe THEN
        v_phases_to_run := ARRAY['SQL_DISCOVERY', 'DB_PROBE'];
    ELSE
        v_phases_to_run := ARRAY['SQL_DISCOVERY'];
    END IF;

    -- 1. Registrar Cabecera Job Discovery
    v_execution_params := pg_catalog.jsonb_build_object(
        'server_ids',          p_server_ids,
        'environment',         p_environment,
        'max_workers',         v_eff_max_workers,
        'force_rescan',        p_force_rescan,
        'run_tcp_check',       v_eff_run_tcp_check,
        'run_db_probe',        v_eff_run_db_probe,
        'tcp_timeout_sec',     v_tcp_timeout_sec,
        'sql_timeout_sec',     v_sql_timeout_sec,
        'db_timeout_sec',      v_db_timeout_sec
    );

    INSERT INTO fdw.jobs (
        job_type, run_date, schedule_filter, orchestrator_pid, execution_params, status
    ) VALUES (
        'DISCOVERY_PIPELINE', CURRENT_DATE, 'DISCOVERY', pg_catalog.pg_backend_pid(), v_execution_params, 'RUNNING'
    )
    RETURNING job_id INTO v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[DBA SQUAD - DISCOVERY] Job #% iniciado | TCP_CHECK: % | DB_PROBE: % | Timeouts: TCP=%s, SQL=%s, DB=%s',
            v_job_id,
            CASE WHEN v_eff_run_tcp_check THEN 'ACTIVO' ELSE 'OMITIDO' END,
            CASE WHEN v_eff_run_db_probe  THEN 'ACTIVO' ELSE 'OMITIDO' END,
            v_tcp_timeout_sec, v_sql_timeout_sec, v_db_timeout_sec;
        RAISE INFO '=========================================================================';
    END IF;

    -- 2. Embudo Fail-Fast Dinámico
    FOREACH v_phase IN ARRAY v_phases_to_run LOOP

        IF v_phase = 'TCP_CHECK' THEN
            INSERT INTO fdw.job_tasks (
                job_id, task_phase, id_server, ip_server, port,
                id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
            )
            SELECT v_job_id, 'TCP_CHECK', s.id_server, s.ip_server, s.port,
                   NULL, 'tcp_port_check', COALESCE(NULLIF(trim(s.default_db), ''), 'default'),
                   'DISCOVERY', 1, v_tcp_timeout_sec + 1, 'PENDING'
            FROM fdw.cat_servers s
            JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
            WHERE s.is_active    = TRUE
              AND d.is_supported = TRUE
              AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
              AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
              AND (
                  p_force_rescan
                  OR NOT EXISTS (
                      SELECT 1 FROM fdw.cat_server_health sh
                      WHERE sh.id_server    = s.id_server
                        AND sh.date_insert >= CURRENT_DATE
                        AND sh.tcp_ok = 1 AND sh.sql_ok = 1
                  )
              )
            ORDER BY s.id_server;

        ELSIF v_phase = 'SQL_DISCOVERY' THEN
            IF v_eff_run_tcp_check THEN
                -- Flujo estándar: solo servidores que pasaron TCP_CHECK en este job
                INSERT INTO fdw.job_tasks (
                    job_id, task_phase, id_server, ip_server, port,
                    id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
                )
                SELECT v_job_id, 'SQL_DISCOVERY', t.id_server, t.ip_server, t.port,
                       NULL, 'sql_version_and_dbs', t.target_db_name,
                       'DISCOVERY', 2, (v_sql_timeout_sec * 2) + 2, 'PENDING'
                FROM fdw.job_tasks t
                WHERE t.job_id     = v_job_id
                  AND t.task_phase = 'TCP_CHECK'
                  AND t.status     = 'SUCCESS'
                ORDER BY t.id_server;
            ELSE
                -- Flujo Cloud / PaaS (p_run_tcp_check = FALSE): encola directo desde cat_servers
                INSERT INTO fdw.job_tasks (
                    job_id, task_phase, id_server, ip_server, port,
                    id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
                )
                SELECT v_job_id, 'SQL_DISCOVERY', s.id_server, s.ip_server, s.port,
                       NULL, 'sql_version_and_dbs', COALESCE(NULLIF(trim(s.default_db), ''), 'default'),
                       'DISCOVERY', 2, (v_sql_timeout_sec * 2) + 2, 'PENDING'
                FROM fdw.cat_servers s
                JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms
                WHERE s.is_active    = TRUE
                  AND d.is_supported = TRUE
                  AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
                  AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
                  AND (
                      p_force_rescan
                      OR NOT EXISTS (
                          SELECT 1 FROM fdw.cat_server_health sh
                          WHERE sh.id_server    = s.id_server
                            AND sh.date_insert >= CURRENT_DATE
                            AND sh.tcp_ok = 1 AND sh.sql_ok = 1
                      )
                  )
                ORDER BY s.id_server;
            END IF;

        ELSIF v_phase = 'DB_PROBE' THEN
            INSERT INTO fdw.job_tasks (
                job_id, task_phase, id_server, ip_server, port,
                id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
            )
            SELECT DISTINCT ON (t.id_server, lower(cdb.db_name))
                   v_job_id, 'DB_PROBE', t.id_server, t.ip_server, t.port,
                   NULL, 'db_select_1_probe', cdb.db_name,
                   'DISCOVERY', 3, v_db_timeout_sec + 1, 'PENDING'
            FROM fdw.job_tasks t
            JOIN fdw.cat_databases cdb
              ON cdb.ip_server   = t.ip_server
             AND cdb.port        = t.port
             AND cdb.date_insert >= CURRENT_DATE
            WHERE t.job_id     = v_job_id
              AND t.task_phase = 'SQL_DISCOVERY'
              AND t.status     = 'SUCCESS'
            ORDER BY t.id_server, lower(cdb.db_name), cdb.date_insert DESC;
        END IF;

        GET DIAGNOSTICS v_phase_tasks = ROW_COUNT;
        v_total_tasks := v_total_tasks + v_phase_tasks;
        UPDATE fdw.jobs SET total_tasks = v_total_tasks WHERE job_id = v_job_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[DISCOVERY - %] Encoladas % tareas...', v_phase, v_phase_tasks;
        END IF;

        LOOP
            -- A. Cosechar workers finalizados (COMMIT agrupado al cierre de la pasada)
            FOR r_finished IN
                SELECT task_id, child_pid, child_cookie, id_server, ip_server, port, target_db_name
                FROM fdw.job_tasks
                WHERE job_id     = v_job_id
                  AND task_phase = v_phase
                  AND status     = 'RUNNING'
                  AND child_pid NOT IN (
                      SELECT pid FROM pg_catalog.pg_stat_activity WHERE backend_type = 'pg_background'
                  )
            LOOP
                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1, $2) AS (result text)', v_ext_schema)
                        USING r_finished.child_pid, r_finished.child_cookie;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1) AS (result text)', v_ext_schema)
                        USING r_finished.child_pid;
                    END IF;

                    IF v_phase = 'TCP_CHECK' THEN
                        SELECT (tcp_ok = 1), error_msg INTO v_probe_ok, v_probe_err
                        FROM fdw.cat_server_health WHERE task_id = r_finished.task_id ORDER BY id DESC LIMIT 1;
                    ELSIF v_phase = 'SQL_DISCOVERY' THEN
                        SELECT (sql_ok = 1), error_msg INTO v_probe_ok, v_probe_err
                        FROM fdw.cat_server_health WHERE task_id = r_finished.task_id ORDER BY id DESC LIMIT 1;
                    ELSE
                        SELECT (is_reachable = 1), error_msg INTO v_probe_ok, v_probe_err
                        FROM fdw.cat_db_health WHERE task_id = r_finished.task_id ORDER BY id DESC LIMIT 1;
                    END IF;

                    IF COALESCE(v_probe_ok, FALSE) THEN
                        UPDATE fdw.job_tasks SET status = 'SUCCESS', ended_at = clock_timestamp() WHERE task_id = r_finished.task_id;
                        v_success_count := v_success_count + 1;
                        IF p_verbose THEN
                            RAISE INFO '    [✓] [%] %:% | BD=% -> OK', v_phase, r_finished.ip_server, r_finished.port, r_finished.target_db_name;
                        END IF;
                    ELSE
                        UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = v_probe_err WHERE task_id = r_finished.task_id;
                        v_failed_count := v_failed_count + 1;
                        IF p_verbose THEN
                            RAISE WARNING '    [X] [%] %:% | BD=% -> %', v_phase, r_finished.ip_server, r_finished.port, r_finished.target_db_name, COALESCE(v_probe_err, 'Probe failed');
                        END IF;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = SQLERRM WHERE task_id = r_finished.task_id;
                    v_failed_count := v_failed_count + 1;
                    BEGIN
                        IF v_is_v2 THEN
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema) USING r_finished.child_pid, r_finished.child_cookie;
                        ELSE
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema) USING r_finished.child_pid;
                        END IF;
                    EXCEPTION WHEN OTHERS THEN NULL; END;
                END;
            END LOOP;
            COMMIT;

            -- B. Timeout Guardián a Nivel de Proceso OS (COMMIT agrupado al cierre de la pasada)
            FOR r_timed_out IN
                SELECT task_id, child_pid, child_cookie, id_server, ip_server, port, target_db_name, process_timeout_sec
                FROM fdw.job_tasks
                WHERE job_id              = v_job_id
                  AND task_phase          = v_phase
                  AND status              = 'RUNNING'
                  AND process_timeout_sec > 0
                  AND EXTRACT(EPOCH FROM (clock_timestamp() - started_at)) >= process_timeout_sec
            LOOP
                BEGIN
                    PERFORM pg_catalog.pg_cancel_backend(r_timed_out.child_pid);
                    PERFORM pg_catalog.pg_sleep(0.2);
                    IF EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE pid = r_timed_out.child_pid) THEN
                        PERFORM pg_catalog.pg_terminate_backend(r_timed_out.child_pid);
                    END IF;
                    BEGIN
                        IF v_is_v2 THEN
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema) USING r_timed_out.child_pid, r_timed_out.child_cookie;
                        ELSE
                            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema) USING r_timed_out.child_pid;
                        END IF;
                    EXCEPTION WHEN OTHERS THEN NULL; END;
                EXCEPTION WHEN OTHERS THEN NULL; END;

                UPDATE fdw.job_tasks
                SET status    = 'TIMED_OUT',
                    ended_at  = clock_timestamp(),
                    error_log = format('Proceso OS cancelado/terminado por exceder process_timeout_sec (%ss).', r_timed_out.process_timeout_sec)
                WHERE task_id = r_timed_out.task_id;

                IF v_phase IN ('TCP_CHECK', 'SQL_DISCOVERY') THEN
                    INSERT INTO fdw.cat_server_health (task_id, id_server, ip_server, port, dbms_name, tcp_ok, sql_ok, error_msg)
                    SELECT r_timed_out.task_id, s.id_server, s.ip_server, s.port, upper(d.name),
                           CASE WHEN v_phase = 'SQL_DISCOVERY' AND v_eff_run_tcp_check THEN 1 ELSE 0 END, 0,
                           format('Process timeout (%ss) en fase %s', r_timed_out.process_timeout_sec, v_phase)
                    FROM fdw.cat_servers s JOIN fdw.cat_dbms d ON d.id_dbms = s.id_dbms WHERE s.id_server = r_timed_out.id_server;
                ELSE
                    INSERT INTO fdw.cat_db_health (task_id, id_server, ip_server, port, db_name, is_reachable, error_msg)
                    VALUES (r_timed_out.task_id, r_timed_out.id_server, r_timed_out.ip_server, r_timed_out.port, r_timed_out.target_db_name, 0,
                            format('Process timeout (%ss) en DB_PROBE', r_timed_out.process_timeout_sec));
                END IF;

                v_failed_count := v_failed_count + 1;
                IF p_verbose THEN
                    RAISE WARNING '    [TIMEOUT] [%] %:% | BD=% excedió %s -> Worker terminado.',
                        v_phase, r_timed_out.ip_server, r_timed_out.port, r_timed_out.target_db_name, r_timed_out.process_timeout_sec;
                END IF;
            END LOOP;
            COMMIT;

            SELECT pg_catalog.count(*) INTO v_active_workers FROM fdw.job_tasks WHERE job_id = v_job_id AND task_phase = v_phase AND status = 'RUNNING';
            SELECT pg_catalog.count(*) INTO v_pending_tasks  FROM fdw.job_tasks WHERE job_id = v_job_id AND task_phase = v_phase AND status = 'PENDING';

            EXIT WHEN (v_active_workers = 0 AND v_pending_tasks = 0);

            -- C. Despachador Paralelo (COMMIT agrupado al cierre de la ráfaga de lanzamiento)
            WHILE v_active_workers < v_eff_max_workers AND v_pending_tasks > 0 LOOP
                SELECT t.task_id, t.id_server, pg_catalog.host(t.ip_server), t.port, t.target_db_name
                INTO v_task_id, v_srv_id, v_ip_text, v_port, v_target_db
                FROM fdw.job_tasks t
                JOIN fdw.cat_servers s ON s.id_server = t.id_server
                WHERE t.job_id     = v_job_id
                  AND t.task_phase = v_phase
                  AND t.status     = 'PENDING'
                  AND (
                      SELECT pg_catalog.count(*) FROM fdw.job_tasks r
                      WHERE r.job_id = v_job_id AND r.id_server = t.id_server AND r.status = 'RUNNING'
                  ) < LEAST(
                      GREATEST(COALESCE((s.custom_params ->> 'max_workers')::INT, v_def_srv_workers), 1),
                      v_hard_cap_srv_workers
                  )
                ORDER BY t.priority ASC, t.task_id ASC
                LIMIT 1;

                EXIT WHEN v_task_id IS NULL;

                IF v_phase = 'TCP_CHECK' THEN
                    v_worker_sql := pg_catalog.format('CALL fdw.sp_worker_tcp_probe(%s, %s, %s);', v_srv_id, v_tcp_timeout_sec, v_task_id);
                ELSIF v_phase = 'SQL_DISCOVERY' THEN
                    v_worker_sql := pg_catalog.format('CALL fdw.sp_worker_sql_discovery(%s, NULL, %s);', v_srv_id, v_task_id);
                ELSE
                    v_worker_sql := pg_catalog.format('CALL fdw.sp_worker_db_probe(%s, %L, %s, NULL, %s);', v_srv_id, v_target_db, v_db_timeout_sec, v_task_id);
                END IF;

                UPDATE fdw.job_tasks SET status = 'RUNNING', started_at = clock_timestamp() WHERE task_id = v_task_id;

                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT pid, cookie FROM %I.pg_background_launch($1)', v_ext_schema)
                        INTO v_child_pid, v_child_cookie USING v_worker_sql;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_launch($1)', v_ext_schema)
                        INTO v_child_pid USING v_worker_sql;
                        v_child_cookie := NULL;
                    END IF;

                    UPDATE fdw.job_tasks SET child_pid = v_child_pid, child_cookie = v_child_cookie WHERE task_id = v_task_id;

                    v_active_workers := v_active_workers + 1;
                    v_pending_tasks  := v_pending_tasks - 1;
                EXCEPTION WHEN OTHERS THEN
                    UPDATE fdw.job_tasks SET status = 'FAILED', ended_at = clock_timestamp(), error_log = SQLERRM WHERE task_id = v_task_id;
                    v_failed_count  := v_failed_count + 1;
                    v_pending_tasks := v_pending_tasks - 1;
                END;

                v_task_id := NULL;
            END LOOP;
            COMMIT;

            PERFORM pg_catalog.pg_sleep(0.25);
        END LOOP;
    END LOOP;

    IF v_is_v2 THEN
        BEGIN EXECUTE pg_catalog.format('SELECT %I.pg_background_detach_all()', v_ext_schema); EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;

    UPDATE fdw.jobs
    SET total_tasks     = v_total_tasks,
        tasks_succeeded = v_success_count,
        tasks_failed    = v_failed_count,
        ended_at        = clock_timestamp(),
        status          = CASE WHEN v_failed_count > 0 THEN 'COMPLETED_WITH_ERRORS' ELSE 'COMPLETED' END
    WHERE job_id = v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[✓] DISCOVERY FINALIZADO -> Job #% | Total: % | OK: % | Fallidas/Inalcanzables: % | Duración: %',
            v_job_id, v_total_tasks, v_success_count, v_failed_count, (clock_timestamp() - v_start_time);
        RAISE INFO '=========================================================================';
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_orchestrate_discovery(INT[], VARCHAR, INT, BOOLEAN, BOOLEAN, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_orchestrate_discovery(INT[], VARCHAR, INT, BOOLEAN, BOOLEAN, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN) IS
'¿QUÉ HACE?: Orquestador paralelo que descubre versiones y bases de datos y certifica la salud de los servidores antes de recolectar.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); registra el job en fdw.jobs/job_tasks, actualiza tablas de salud/topología e informa avance si p_verbose=TRUE.
FUNCIONAMIENTO: Ejecuta en paralelo un embudo Fail-Fast en 3 fases (TCP_CHECK -> SQL_DISCOVERY -> DB_PROBE) con control de timeouts OS y concurrencia.
PARÁMETROS:
- p_server_ids (INT[], default NULL): NULL = Todos los servidores activos | Arreglo INT[] = Solo esos IDs.
- p_environment (VARCHAR, default NULL): NULL = Todos los ambientes | Ej. PROD, QA, LAB.
- p_max_workers (INT, default NULL): Máximo de workers paralelos; NULL usa hasta 15 (tope global_max_workers).
- p_force_rescan (BOOLEAN, default FALSE): FALSE = Omite servidores ya certificados hoy | TRUE = Re-escanea todo.
- p_run_tcp_check (BOOLEAN, default NULL): NULL = Lee discovery_enable_tcp_check | TRUE = Sonda TCP | FALSE = Omite TCP (Cloud/PaaS).
- p_run_db_probe (BOOLEAN, default NULL): NULL = Lee discovery_enable_db_probe | TRUE = SELECT 1 por cada BD | FALSE = Omite DB_PROBE (+6,000 servidores).
- p_cutoff_time (TIME, default NULL): Hora máxima para encolar tareas; NULL = Sin límite.
- p_kill_active_on_cutoff (BOOLEAN, default FALSE): TRUE = Termina workers activos al llegar a p_cutoff_time | FALSE = Solo omite pendientes.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL lee SET fdw.vault_key.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso en consola | FALSE = Silencioso.';





/* =========================================================================================
   NOMBRE      : fdw.sp_orchestrate_remote_tasks
   ¿QUÉ HACE?  : Orquestador principal de recolección masiva. Obtiene todas las consultas
                 agendadas para una fecha, las ejecuta en paralelo usando múltiples procesos
                 pg_background y consolida las fotografías vigentes al finalizar.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); crea el registro del Job en fdw.jobs,
                 administra la cola en fdw.job_tasks, llena las tablas históricas/vigentes y
                 muestra el resumen en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Limpia jobs huérfanos previos (Self-Healing), consulta fdw.fn_get_scheduled_queries,
                 despacha workers respetando el límite global y el límite por servidor, vigila
                 timeouts de proceso OS y, si p_consolidate_snapshots = TRUE, actualiza las tablas
                 de última foto vigente.

   PARÁMETROS  :
   - p_run_date (DATE | Default: CURRENT_DATE):
       Fecha operativa para la cual se evaluará la agenda y se recolectarán los datos.

   - p_schedule_code (VARCHAR | Default: NULL):
       Permite ejecutar un ciclo específico o dejar que el motor decida automáticamente.
       • NULL = Ejecuta todos los ciclos automáticos que tocan en p_run_date.
       • '<CÓDIGO>' (ej. 'MONTHLY', 'ON_DEMAND') = Fuerza únicamente las tareas de ese ciclo.

   - p_server_ids (INT[] | Default: NULL):
       Filtra los servidores a recolectar.
       • NULL = Todos los servidores activos.
       • ARRAY[1, 5, ...] = Solo los IDs de servidor indicados.

   - p_environment (VARCHAR | Default: NULL):
       Filtra por ambiente (ej. 'PROD', 'QA', 'LAB').
       • NULL = Todos los ambientes.

   - p_max_workers (INT | Default: NULL):
       Número máximo de workers paralelos simultáneos.
       • NULL = Usa hasta 10 workers (respetando global_max_workers en fdw.config).

   - p_require_healthy (BOOLEAN | Default: TRUE):
       Controla si se exige certificación de salud del día (Discovery) antes de recolectar.
       • TRUE  = Solo recolecta en servidores sanos hoy (tcp_ok=1, sql_ok=1) y BDs sanas hoy
                 (o último inventario cat_databases si discovery_enable_db_probe=false).
       • FALSE = Modo bypass: omite revisión de salud y recolecta usando el último inventario
                 conocido en cat_databases/cat_versions.

   - p_cutoff_time (TIME | Default: NULL):
       Hora límite del día para detener el lanzamiento de tareas pendientes.
       • NULL = Sin límite de horario.

   - p_kill_active_on_cutoff (BOOLEAN | Default: FALSE):
       • FALSE = Permite terminar los workers en ejecución al llegar a p_cutoff_time.
       • TRUE  = Mata inmediatamente también los workers activos al llegar a p_cutoff_time.

   - p_vault_key (TEXT | Default: NULL):
       Llave maestra de bóveda. Si es NULL, lee SET fdw.vault_key.

   - p_keep_history (BOOLEAN | Default: TRUE):
       Define si se conserva el detalle de tareas del job en fdw.job_tasks al terminar.
       • TRUE  = Conserva todo el historial forense de tareas en fdw.job_tasks.
       • FALSE = Borra las filas de fdw.job_tasks de ese job al finalizar.

   - p_consolidate_snapshots (BOOLEAN | Default: TRUE):
       Define si al terminar la recolección se actualizan las tablas de fotografía vigente
       (keep_latest_snapshot = TRUE).
       • TRUE  = Ejecuta automáticamente fdw.sp_consolidate_current_snapshots al cierre.
       • FALSE = Solo inserta en las tablas históricas (his_*) sin refrescar la tabla vigente.

   - p_verbose (BOOLEAN | Default: FALSE):
       • TRUE  = Imprime en pantalla cada tarea despachada, finalizada y el resumen final.
       • FALSE = Ejecución silenciosa (ideal para cron / pg_cron).
========================================================================================= */

CREATE OR REPLACE PROCEDURE fdw.sp_orchestrate_remote_tasks(
    IN p_run_date               DATE    DEFAULT CURRENT_DATE,
    IN p_schedule_code          VARCHAR DEFAULT NULL,
    IN p_server_ids             INT[]   DEFAULT NULL,
    IN p_environment            VARCHAR DEFAULT NULL,
    IN p_max_workers            INT     DEFAULT NULL,
    IN p_require_healthy        BOOLEAN DEFAULT TRUE,
    IN p_cutoff_time            TIME    DEFAULT NULL,
    IN p_kill_active_on_cutoff  BOOLEAN DEFAULT FALSE,
    IN p_vault_key              TEXT    DEFAULT NULL,
    IN p_keep_history           BOOLEAN DEFAULT TRUE,
    IN p_consolidate_snapshots  BOOLEAN DEFAULT TRUE,
    IN p_verbose                BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_job_id                BIGINT;
    v_start_time            TIMESTAMPTZ := clock_timestamp();
    v_execution_params      JSONB;

    v_ext_version           TEXT;
    v_ext_schema            TEXT;
    v_is_v2                 BOOLEAN := FALSE;

    v_global_max_workers    INT;
    v_def_srv_workers       INT;
    v_hard_cap_srv_workers  INT;
    v_def_proc_timeout_sec  INT;
    v_eff_max_workers       INT;
    v_max_worker_processes  INT;

    v_vault_key             TEXT;
    r_cred                  RECORD;

    v_orphaned_job          RECORD;
    v_healed_count          INT := 0;

    v_total_tasks           INT := 0;
    v_success_count         INT := 0;
    v_failed_count          INT := 0;
    v_active_workers        INT := 0;
    v_pending_tasks         INT := 0;

    r_finished              RECORD;
    r_timed_out             RECORD;
    v_task_id               BIGINT;
    v_srv_id                INT;
    v_ip_text               TEXT;
    v_port                  INT;
    v_qry_id                INT;
    v_qry_name              TEXT;
    v_target_db             TEXT;
    v_worker_sql            TEXT;
    v_child_pid             INT;
    v_child_cookie          BIGINT;
    v_log_has_rows          BOOLEAN;
    v_log_has_err           BOOLEAN;
    v_log_err               TEXT;
BEGIN
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    -- 0. Pre-Flight Checks
    SELECT e.extversion, n.nspname
    INTO v_ext_version, v_ext_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_background';

    IF v_ext_version IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [INFRAESTRUCTURA]: La extensión "pg_background" no está instalada en esta base de datos.';
    END IF;

    IF pg_catalog.split_part(v_ext_version, '.', 1)::INT >= 2 THEN
        v_is_v2 := TRUE;
    END IF;

    SELECT COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'global_max_workers'), 80),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_workers_per_server'), 2),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'hard_cap_workers_per_server'), 15),
           COALESCE((SELECT value::INT FROM fdw.config WHERE name = 'default_process_timeout_sec'), 1200),
           pg_catalog.current_setting('max_worker_processes')::INT
    INTO v_global_max_workers, v_def_srv_workers, v_hard_cap_srv_workers, v_def_proc_timeout_sec, v_max_worker_processes;

    v_eff_max_workers := COALESCE(p_max_workers, LEAST(10, v_global_max_workers));

    IF v_eff_max_workers < 1 OR v_eff_max_workers > v_global_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [CONCURRENCIA]: Workers solicitados (%) fuera del rango permitido [1 - %] en fdw.config.',
            v_eff_max_workers, v_global_max_workers;
    END IF;

    IF v_max_worker_processes <= v_eff_max_workers THEN
        RAISE EXCEPTION 'CRITICAL [KERNEL]: max_worker_processes (%) debe ser mayor a los workers solicitados (%).',
            v_max_worker_processes, v_eff_max_workers;
    END IF;

    v_vault_key := COALESCE(NULLIF(p_vault_key, ''), NULLIF(pg_catalog.current_setting('fdw.vault_key', true), ''));
    IF v_vault_key IS NULL THEN
        RAISE EXCEPTION 'CRITICAL [SEGURIDAD]: Llave de bóveda no proporcionada (p_vault_key o SET fdw.vault_key).';
    END IF;

    -- Validar solo las credenciales únicas utilizadas por los servidores activos en el alcance de esta ejecución
    FOR r_cred IN
        SELECT DISTINCT l.id_credential, l.auth_user, l.auth_password, l.is_active
        FROM fdw.cat_servers s
        JOIN fdw.cat_dbms d   ON d.id_dbms       = s.id_dbms
        JOIN fdw.cat_logins l ON l.id_credential = s.id_credential
        WHERE s.is_active    = TRUE
          AND d.is_supported = TRUE
          AND (p_server_ids  IS NULL OR s.id_server = ANY(p_server_ids))
          AND (p_environment IS NULL OR upper(COALESCE(s.environment, 'PROD')) = upper(trim(p_environment)))
    LOOP
        IF NOT r_cred.is_active THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La credencial id_credential=% (%) asignada a servidores en alcance está inactiva.',
                r_cred.id_credential, r_cred.auth_user;
        END IF;

        BEGIN
            PERFORM fdw.pgp_sym_decrypt(r_cred.auth_password, v_vault_key);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'CRITICAL [BÓVEDA]: La llave proporcionada no pudo descifrar id_credential=% (%): %',
                r_cred.id_credential, r_cred.auth_user, SQLERRM;
        END;
    END LOOP;

    -- Propagar llave en GUC de sesión padre para que pg_background la herede en sentencia única CALL
    PERFORM pg_catalog.set_config('fdw.vault_key', v_vault_key, false);

    -- 1. Self-Healing
    FOR v_orphaned_job IN (
        SELECT j.job_id
        FROM fdw.jobs j
        WHERE j.status = 'RUNNING'
          AND NOT EXISTS (
              SELECT 1 FROM pg_catalog.pg_stat_activity a
              WHERE a.pid = j.orchestrator_pid
                AND a.pid <> pg_catalog.pg_backend_pid()
                AND a.state <> 'idle'
          )
          AND NOT EXISTS (
              SELECT 1 FROM fdw.job_tasks t
              JOIN pg_catalog.pg_stat_activity a ON a.pid = t.child_pid
              WHERE t.job_id = j.job_id
                AND t.status = 'RUNNING'
                AND a.backend_type = 'pg_background'
          )
        FOR UPDATE OF j SKIP LOCKED
    ) LOOP
        UPDATE fdw.job_tasks
        SET status    = 'ABORTED_ORPHAN',
            ended_at  = pg_catalog.clock_timestamp(),
            error_log = 'Orchestrator backend terminated unexpectedly before task completion.'
        WHERE job_id = v_orphaned_job.job_id
          AND status IN ('PENDING', 'RUNNING');

        UPDATE fdw.jobs
        SET status          = 'ABORTED_ORPHAN',
            ended_at        = pg_catalog.clock_timestamp(),
            tasks_succeeded = (SELECT pg_catalog.count(*) FROM fdw.job_tasks WHERE job_id = v_orphaned_job.job_id AND status = 'SUCCESS'),
            tasks_failed    = (SELECT pg_catalog.count(*) FROM fdw.job_tasks WHERE job_id = v_orphaned_job.job_id AND status <> 'SUCCESS')
        WHERE job_id = v_orphaned_job.job_id;

        v_healed_count := v_healed_count + 1;
        IF p_verbose THEN
            RAISE WARNING '[SELF-HEALING] Job huérfano # % cerrado como ABORTED_ORPHAN.', v_orphaned_job.job_id;
        END IF;
    END LOOP;
    COMMIT;

    -- 2. Crear Cabecera Maestra
    v_execution_params := pg_catalog.jsonb_build_object(
        'run_date',               p_run_date,
        'schedule_code',          p_schedule_code,
        'server_ids_filter',      p_server_ids,
        'environment_filter',     p_environment,
        'max_workers',            v_eff_max_workers,
        'default_srv_workers',    v_def_srv_workers,
        'hard_cap_srv_workers',   v_hard_cap_srv_workers,
        'default_proc_timeout',   v_def_proc_timeout_sec,
        'require_healthy',        p_require_healthy,
        'cutoff_time',            p_cutoff_time,
        'kill_active_on_cutoff',  p_kill_active_on_cutoff,
        'consolidate_snapshots',  p_consolidate_snapshots,
        'pg_background_version',  v_ext_version,
        'pg_background_schema',   v_ext_schema
    );

    INSERT INTO fdw.jobs (
        job_type, run_date, schedule_filter, orchestrator_pid, execution_params, status
    ) VALUES (
        CASE WHEN p_schedule_code IS NOT NULL THEN 'SCHEDULE_' || pg_catalog.upper(p_schedule_code) ELSE 'FULL_AUTO_PIPELINE' END,
        p_run_date,
        NULLIF(pg_catalog.upper(pg_catalog.btrim(p_schedule_code)), ''),
        pg_catalog.pg_backend_pid(),
        v_execution_params,
        'RUNNING'
    )
    RETURNING job_id INTO v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[DBA SQUAD - ORCHESTRATOR] Job #% iniciado (PID: % | pg_background % en %)',
            v_job_id, pg_catalog.pg_backend_pid(), v_ext_version, v_ext_schema;
        RAISE INFO 'Fecha Agenda: % | Ciclo: % | Workers: % | Default/Srv: % (Cap: %) | ProcTimeoutDefault: %s',
            p_run_date, COALESCE(p_schedule_code, 'AUTO (ALL DUE)'), v_eff_max_workers,
            v_def_srv_workers, v_hard_cap_srv_workers, v_def_proc_timeout_sec;
        RAISE INFO '=========================================================================';
    END IF;

    -- 3. Poblar Cola de Recolección Agendada desde fn_get_scheduled_queries
    INSERT INTO fdw.job_tasks (
        job_id, task_phase, id_server, ip_server, port,
        id_query, query_name, target_db_name, schedule_code, priority, process_timeout_sec, status
    )
    SELECT v_job_id,
           'COLLECTION',
           sq.id_server,
           sq.ip_server,
           sq.port,
           sq.id_query,
           sq.query_name,
           sq.target_db_name,
           sq.schedule_code,
           sq.priority,
           COALESCE(sq.process_timeout_sec, v_def_proc_timeout_sec),
           'PENDING'
    FROM fdw.fn_get_scheduled_queries(
        p_run_date        => p_run_date,
        p_schedule_code   => p_schedule_code,
        p_server_ids      => p_server_ids,
        p_environment     => p_environment,
        p_require_healthy => p_require_healthy
    ) sq
    ORDER BY sq.priority ASC, sq.id_server ASC, sq.id_query ASC, sq.target_db_name ASC;

    GET DIAGNOSTICS v_total_tasks = ROW_COUNT;

    UPDATE fdw.jobs
    SET total_tasks = v_total_tasks
    WHERE job_id = v_job_id;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '[COLLECTION] Encoladas % tareas agendadas para %...', v_total_tasks, p_run_date;
    END IF;

    -- 4. Bucle de Despacho, Timeout Guardián por Proceso OS y Cosecha Forense por task_id
    LOOP
        -- A. Cosechar workers terminados (COMMIT agrupado al cierre de la pasada)
        FOR r_finished IN
            SELECT task_id, child_pid, child_cookie, id_server, ip_server, port,
                   id_query, query_name, target_db_name
            FROM fdw.job_tasks
            WHERE job_id     = v_job_id
              AND task_phase = 'COLLECTION'
              AND status     = 'RUNNING'
              AND child_pid NOT IN (
                  SELECT pid FROM pg_catalog.pg_stat_activity WHERE backend_type = 'pg_background'
              )
        LOOP
            BEGIN
                IF v_is_v2 THEN
                    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1, $2) AS (result text)', v_ext_schema)
                    USING r_finished.child_pid, r_finished.child_cookie;
                ELSE
                    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_background_result($1) AS (result text)', v_ext_schema)
                    USING r_finished.child_pid;
                END IF;

                SELECT (COUNT(*) > 0),
                       BOOL_OR(status <> 'OK'),
                       MAX(error_msg) FILTER (WHERE status <> 'OK')
                INTO v_log_has_rows, v_log_has_err, v_log_err
                FROM fdw.log_exec_query
                WHERE task_id = r_finished.task_id;

                IF v_log_has_rows AND NOT COALESCE(v_log_has_err, FALSE) THEN
                    UPDATE fdw.job_tasks
                    SET status   = 'SUCCESS',
                        ended_at = pg_catalog.clock_timestamp()
                    WHERE task_id = r_finished.task_id;
                    v_success_count := v_success_count + 1;

                    IF p_verbose THEN
                        RAISE INFO '    [✓] TASK #% OK -> %:% | BD=% | Query=%',
                            r_finished.task_id, r_finished.ip_server, r_finished.port,
                            r_finished.target_db_name, r_finished.query_name;
                    END IF;
                ELSE
                    UPDATE fdw.job_tasks
                    SET status    = 'FAILED',
                        ended_at  = pg_catalog.clock_timestamp(),
                        error_log = COALESCE(v_log_err, 'Fallo de validación temprana o ejecución (ver WARNING/catálogo).')
                    WHERE task_id = r_finished.task_id;
                    v_failed_count := v_failed_count + 1;

                    IF p_verbose THEN
                        RAISE WARNING '    [X] TASK #% FAILED -> %:% | BD=% | Query=% | Motivo: %',
                            r_finished.task_id, r_finished.ip_server, r_finished.port,
                            r_finished.target_db_name, r_finished.query_name, COALESCE(v_log_err, 'Ver WARNING');
                    END IF;
                END IF;

            EXCEPTION WHEN OTHERS THEN
                UPDATE fdw.job_tasks
                SET status    = 'FAILED',
                    ended_at  = pg_catalog.clock_timestamp(),
                    error_log = SQLERRM
                WHERE task_id = r_finished.task_id;
                v_failed_count := v_failed_count + 1;

                IF p_verbose THEN
                    RAISE WARNING '    [X] TASK #% WORKER CRASH -> %:% | Query=% | Error: %',
                        r_finished.task_id, r_finished.ip_server, r_finished.port, r_finished.query_name, SQLERRM;
                END IF;

                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema)
                        USING r_finished.child_pid, r_finished.child_cookie;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema)
                        USING r_finished.child_pid;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    NULL;
                END;
            END;
        END LOOP;
        COMMIT;

        -- B. Timeout Guardián a Nivel de Proceso OS (COMMIT agrupado al cierre de la pasada)
        FOR r_timed_out IN
            SELECT task_id, child_pid, child_cookie, ip_server, port, query_name, target_db_name, process_timeout_sec
            FROM fdw.job_tasks
            WHERE job_id              = v_job_id
              AND task_phase          = 'COLLECTION'
              AND status              = 'RUNNING'
              AND process_timeout_sec > 0
              AND EXTRACT(EPOCH FROM (pg_catalog.clock_timestamp() - started_at)) >= process_timeout_sec
        LOOP
            BEGIN
                PERFORM pg_catalog.pg_cancel_backend(r_timed_out.child_pid);
                PERFORM pg_catalog.pg_sleep(0.3);
                IF EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE pid = r_timed_out.child_pid) THEN
                    PERFORM pg_catalog.pg_terminate_backend(r_timed_out.child_pid);
                END IF;

                BEGIN
                    IF v_is_v2 THEN
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema)
                        USING r_timed_out.child_pid, r_timed_out.child_cookie;
                    ELSE
                        EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema)
                        USING r_timed_out.child_pid;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    NULL;
                END;
            EXCEPTION WHEN OTHERS THEN
                NULL;
            END;

            UPDATE fdw.job_tasks
            SET status    = 'TIMED_OUT',
                ended_at  = pg_catalog.clock_timestamp(),
                error_log = format('Worker terminado por exceder process_timeout_sec (%ss).', r_timed_out.process_timeout_sec)
            WHERE task_id = r_timed_out.task_id;

            v_failed_count := v_failed_count + 1;
            IF p_verbose THEN
                RAISE WARNING '    [TIMEOUT] TASK #% -> %:% | BD=% | Query=% excedió %s -> Worker terminado.',
                    r_timed_out.task_id, r_timed_out.ip_server, r_timed_out.port,
                    r_timed_out.target_db_name, r_timed_out.query_name, r_timed_out.process_timeout_sec;
            END IF;
        END LOOP;
        COMMIT;

        -- C. Control de Cutoff Time
        IF p_cutoff_time IS NOT NULL AND (pg_catalog.clock_timestamp()::TIME) >= p_cutoff_time THEN
            UPDATE fdw.job_tasks
            SET status    = 'SKIPPED_TIME_LIMIT',
                ended_at  = pg_catalog.clock_timestamp(),
                error_log = 'Cutoff time reached while task was PENDING.'
            WHERE job_id = v_job_id
              AND status = 'PENDING';
            COMMIT;

            IF p_kill_active_on_cutoff THEN
                FOR r_finished IN
                    SELECT task_id, child_pid, child_cookie, ip_server, query_name
                    FROM fdw.job_tasks
                    WHERE job_id = v_job_id
                      AND status = 'RUNNING'
                LOOP
                    BEGIN
                        PERFORM pg_catalog.pg_cancel_backend(r_finished.child_pid);
                        PERFORM pg_catalog.pg_sleep(0.5);
                        IF EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE pid = r_finished.child_pid) THEN
                            PERFORM pg_catalog.pg_terminate_backend(r_finished.child_pid);
                        END IF;

                        BEGIN
                            IF v_is_v2 THEN
                                EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1, $2)', v_ext_schema)
                                USING r_finished.child_pid, r_finished.child_cookie;
                            ELSE
                                EXECUTE pg_catalog.format('SELECT %I.pg_background_detach($1)', v_ext_schema)
                                USING r_finished.child_pid;
                            END IF;
                        EXCEPTION WHEN OTHERS THEN
                            NULL;
                        END;

                        UPDATE fdw.job_tasks
                        SET status    = 'ABORTED_BY_CUTOFF',
                            ended_at  = pg_catalog.clock_timestamp(),
                            error_log = 'Worker terminado forzosamente al alcanzar p_cutoff_time.'
                        WHERE task_id = r_finished.task_id;
                    EXCEPTION WHEN OTHERS THEN
                        UPDATE fdw.job_tasks
                        SET status    = 'ABORTED_BY_CUTOFF',
                            ended_at  = pg_catalog.clock_timestamp(),
                            error_log = SQLERRM
                        WHERE task_id = r_finished.task_id;
                    END;
                END LOOP;
                COMMIT;
            END IF;
        END IF;

        SELECT pg_catalog.count(*) INTO v_active_workers
        FROM fdw.job_tasks
        WHERE job_id = v_job_id AND task_phase = 'COLLECTION' AND status = 'RUNNING';

        SELECT pg_catalog.count(*) INTO v_pending_tasks
        FROM fdw.job_tasks
        WHERE job_id = v_job_id AND task_phase = 'COLLECTION' AND status = 'PENDING';

        EXIT WHEN (v_active_workers = 0 AND v_pending_tasks = 0);

        -- D. Despachador Concurrente (Sentencia única CALL para permitir COMMIT interno por lote; COMMIT agrupado por ráfaga)
        WHILE v_active_workers < v_eff_max_workers AND v_pending_tasks > 0 LOOP
            IF p_cutoff_time IS NOT NULL AND (pg_catalog.clock_timestamp()::TIME) >= p_cutoff_time THEN
                EXIT;
            END IF;

            SELECT t.task_id, t.id_server, pg_catalog.host(t.ip_server), t.port,
                   t.id_query, t.query_name, t.target_db_name
            INTO v_task_id, v_srv_id, v_ip_text, v_port, v_qry_id, v_qry_name, v_target_db
            FROM fdw.job_tasks t
            JOIN fdw.cat_servers s ON s.id_server = t.id_server
            WHERE t.job_id     = v_job_id
              AND t.task_phase = 'COLLECTION'
              AND t.status     = 'PENDING'
              AND (
                  SELECT pg_catalog.count(*)
                  FROM fdw.job_tasks r
                  WHERE r.job_id    = v_job_id
                    AND r.id_server = t.id_server
                    AND r.status    = 'RUNNING'
              ) < LEAST(
                  GREATEST(COALESCE((s.custom_params ->> 'max_workers')::INT, v_def_srv_workers), 1),
                  v_hard_cap_srv_workers
              )
            ORDER BY t.priority ASC, t.task_id ASC
            LIMIT 1;

            EXIT WHEN v_task_id IS NULL;

            -- Sentencia única CALL heredando fdw.vault_key de la sesión padre
            v_worker_sql := pg_catalog.format(
                'CALL fdw.sp_execute_remote_query(%s, %s, %L, NULL, FALSE, %s);',
                v_srv_id, v_qry_id, v_target_db, v_task_id
            );

            UPDATE fdw.job_tasks
            SET status     = 'RUNNING',
                started_at = pg_catalog.clock_timestamp()
            WHERE task_id = v_task_id;

            BEGIN
                IF v_is_v2 THEN
                    EXECUTE pg_catalog.format('SELECT pid, cookie FROM %I.pg_background_launch($1)', v_ext_schema)
                    INTO v_child_pid, v_child_cookie
                    USING v_worker_sql;
                ELSE
                    EXECUTE pg_catalog.format('SELECT %I.pg_background_launch($1)', v_ext_schema)
                    INTO v_child_pid
                    USING v_worker_sql;
                    v_child_cookie := NULL;
                END IF;

                UPDATE fdw.job_tasks
                SET child_pid    = v_child_pid,
                    child_cookie = v_child_cookie
                WHERE task_id = v_task_id;

                IF p_verbose THEN
                    RAISE INFO '    [>] DISPATCH TASK #% -> PID=% | %:% | BD=% | Query=%',
                        v_task_id, v_child_pid, v_ip_text, v_port, v_target_db, v_qry_name;
                END IF;

                v_active_workers := v_active_workers + 1;
                v_pending_tasks  := v_pending_tasks - 1;
            EXCEPTION WHEN OTHERS THEN
                UPDATE fdw.job_tasks
                SET status    = 'FAILED',
                    ended_at  = pg_catalog.clock_timestamp(),
                    error_log = 'pg_background_launch error: ' || SQLERRM
                WHERE task_id = v_task_id;
                v_failed_count  := v_failed_count + 1;
                v_pending_tasks := v_pending_tasks - 1;
            END;

            v_task_id := NULL;
        END LOOP;
        COMMIT;

        PERFORM pg_catalog.pg_sleep(0.5);
    END LOOP;

    -- 5. Cierre, Consolidación Local Post-Job y Limpieza
    IF v_is_v2 THEN
        BEGIN
            EXECUTE pg_catalog.format('SELECT %I.pg_background_detach_all()', v_ext_schema);
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
    END IF;

    IF p_consolidate_snapshots AND v_success_count > 0 THEN
        CALL fdw.sp_consolidate_current_snapshots(
            p_job_id          => v_job_id,
            p_id_target_table => NULL,
            p_verbose         => p_verbose
        );
    END IF;

    UPDATE fdw.jobs
    SET total_tasks     = v_total_tasks,
        tasks_succeeded = v_success_count,
        tasks_failed    = v_failed_count,
        ended_at        = pg_catalog.clock_timestamp(),
        status          = CASE
            WHEN EXISTS (SELECT 1 FROM fdw.job_tasks WHERE job_id = v_job_id AND status IN ('SKIPPED_TIME_LIMIT', 'ABORTED_BY_CUTOFF'))
                THEN 'COMPLETED_WITH_CUTOFF'
            WHEN v_failed_count > 0
                THEN 'COMPLETED_WITH_ERRORS'
            ELSE 'COMPLETED'
        END
    WHERE job_id = v_job_id;

    IF NOT p_keep_history THEN
        DELETE FROM fdw.job_tasks WHERE job_id = v_job_id;
    END IF;
    COMMIT;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[✓] ORQUESTACIÓN FINALIZADA -> Job #% | Total: % | OK: % | Fallidas: % | Duración: %',
            v_job_id, v_total_tasks, v_success_count, v_failed_count, (pg_catalog.clock_timestamp() - v_start_time);
        RAISE INFO '=========================================================================';
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_orchestrate_remote_tasks(DATE, VARCHAR, INT[], VARCHAR, INT, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN, BOOLEAN, BOOLEAN) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_orchestrate_remote_tasks(DATE, VARCHAR, INT[], VARCHAR, INT, BOOLEAN, TIME, BOOLEAN, TEXT, BOOLEAN, BOOLEAN, BOOLEAN) IS
'¿QUÉ HACE?: Orquestador paralelo que ejecuta todas las consultas agendadas para una fecha y consolida las tablas de fotografía vigente.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); registra el job en fdw.jobs/job_tasks, ingesta datos en tablas destino y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Limpia jobs huérfanos, obtiene tareas desde fn_get_scheduled_queries, las despacha en paralelo con pg_background y consolida snapshots.
PARÁMETROS:
- p_run_date (DATE, default CURRENT_DATE): Fecha de agenda a ejecutar.
- p_schedule_code (VARCHAR, default NULL): NULL = Todos los ciclos que tocan en p_run_date | Valor = Fuerza solo ese ciclo.
- p_server_ids (INT[], default NULL): NULL = Todos los servidores activos | Arreglo INT[] = Solo esos IDs.
- p_environment (VARCHAR, default NULL): NULL = Todos los ambientes | Ej. PROD, QA, LAB.
- p_max_workers (INT, default NULL): Máximo de workers simultáneos; NULL usa hasta 10.
- p_require_healthy (BOOLEAN, default TRUE): TRUE = Exige salud certificada hoy | FALSE = Usa último inventario conocido sin revisar salud.
- p_cutoff_time (TIME, default NULL): Hora máxima para iniciar nuevas tareas; NULL = Sin límite.
- p_kill_active_on_cutoff (BOOLEAN, default FALSE): TRUE = Mata workers activos al llegar a p_cutoff_time | FALSE = Solo omite pendientes.
- p_vault_key (TEXT, default NULL): Llave maestra de bóveda; NULL lee SET fdw.vault_key.
- p_keep_history (BOOLEAN, default TRUE): TRUE = Conserva detalle en fdw.job_tasks | FALSE = Limpia tareas del job al terminar.
- p_consolidate_snapshots (BOOLEAN, default TRUE): TRUE = Refresca tablas de foto vigente al cierre | FALSE = Solo ingesta histórica.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso en consola | FALSE = Silencioso.';




/* =========================================================================================
   NOMBRE      : fdw.sp_consolidate_current_snapshots
   ¿QUÉ HACE?  : Actualiza las tablas de "fotografía vigente" (<esquema>.<tabla>) combinando
                 los datos nuevos recolectados hoy con los datos previos de los servidores que
                 no corrieron hoy, sin dejar la tabla vacía ni perder permisos o índices.
   ¿QUÉ RETORNA?:
                 No retorna filas ni valores (PROCEDIMIENTO); actualiza las tablas vigentes,
                 registra el progreso por etapa en fdw.log_snapshot_consolidation y muestra avance
                 en consola si p_verbose = TRUE.
   FUNCIONAMIENTO:
                 Para cada tabla con keep_latest_snapshot = TRUE que tuvo ejecuciones exitosas en
                 el job: arma el resultado en una tabla temporal UNLOGGED (sin generar WAL),
                 hace TRUNCATE + INSERT atómico sobre la tabla vigente y ejecuta ANALYZE.

   PARÁMETROS  :
   - p_job_id (BIGINT | Obligatorio):
       ID del job de recolección (fdw.jobs.job_id) cuyos datos exitosos se van a consolidar.

   - p_id_target_table (INT | Default: NULL):
       Permite consolidar una sola tabla específica o todas las del job.
       • NULL = Consolida todas las tablas vigentes que tuvieron éxito en p_job_id.
       • <id> = Consolida únicamente la tabla indicada (fdw.cat_target_tables.id_target_table).

   - p_verbose (BOOLEAN | Default: FALSE):
       • TRUE  = Muestra en pantalla el avance de las 4 etapas por cada tabla procesada.
       • FALSE = Ejecución silenciosa.
========================================================================================= */
CREATE OR REPLACE PROCEDURE fdw.sp_consolidate_current_snapshots(
    IN p_job_id          BIGINT,
    IN p_id_target_table INT     DEFAULT NULL,
    IN p_verbose         BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_batch_t0          TIMESTAMPTZ := clock_timestamp();
    v_t0                TIMESTAMPTZ;
    v_step_t0           TIMESTAMPTZ;
    r_tbl               RECORD;
    v_total_tables      INT := 0;
    v_table_seq         INT := 0;
    v_pct_overall       NUMERIC(5,2);
    v_consolidation_id  BIGINT;
    v_hist_table        TEXT;
    v_stage_table       TEXT;
    v_data_cols         TEXT;
    v_ok_servers_cnt    INT;
    v_rows_new          BIGINT;
    v_rows_kept         BIGINT;
    v_sql               TEXT;
BEGIN
    PERFORM pg_catalog.set_config('client_min_messages', 'notice', false);
    PERFORM pg_catalog.set_config('search_path', 'fdw, pg_catalog, pg_temp', false);

    IF NOT EXISTS (SELECT 1 FROM fdw.jobs WHERE job_id = p_job_id) THEN
        RAISE EXCEPTION 'CRITICAL [CONSOLIDATE]: No existe job_id=% en fdw.jobs.', p_job_id;
    END IF;

    INSERT INTO fdw.log_snapshot_consolidation (
        job_id, id_target_table, target_schema, target_table, hist_table,
        table_seq, total_tables, current_stage, stage_updated_at
    )
    SELECT
        p_job_id,
        u.id_target_table,
        u.target_schema,
        u.target_table,
        'his_' || u.target_table,
        ROW_NUMBER() OVER (ORDER BY u.id_target_table),
        COUNT(*) OVER (),
        'PENDING',
        clock_timestamp()
    FROM (
        SELECT DISTINCT
               tt.id_target_table,
               tt.target_schema,
               tt.target_table
        FROM fdw.job_tasks jt
        JOIN fdw.cat_queries q        ON q.id_query         = jt.id_query
        JOIN fdw.cat_target_tables tt ON tt.id_target_table = q.id_target_table
        WHERE jt.job_id               = p_job_id
          AND jt.task_phase           = 'COLLECTION'
          AND jt.status               = 'SUCCESS'
          AND tt.keep_latest_snapshot = TRUE
          AND tt.is_active            = TRUE
          AND (p_id_target_table IS NULL OR tt.id_target_table = p_id_target_table)
    ) u
    ON CONFLICT (job_id, id_target_table) DO UPDATE
    SET table_seq        = EXCLUDED.table_seq,
        total_tables     = EXCLUDED.total_tables,
        current_stage    = 'PENDING',
        ok_servers_cnt   = 0,
        rows_new         = 0,
        rows_kept        = 0,
        started_at       = NULL,
        stage_updated_at = clock_timestamp(),
        ended_at         = NULL,
        error_msg        = NULL;

    GET DIAGNOSTICS v_total_tables = ROW_COUNT;
    COMMIT;

    IF v_total_tables = 0 THEN
        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT] Job #% -> No hay tablas con keep_latest_snapshot=TRUE pendientes de consolidación.', p_job_id;
        END IF;
        RETURN;
    END IF;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[SNAPSHOT CONSOLIDATION] Job #% -> Iniciando consolidación de % tabla(s) vigentes...',
            p_job_id, v_total_tables;
        RAISE INFO 'Monitoreo en vivo desde otra sesión: SELECT * FROM fdw.vw_snapshot_progress WHERE job_id = %;', p_job_id;
        RAISE INFO '=========================================================================';
    END IF;

    FOR r_tbl IN
        SELECT consolidation_id,
               id_target_table,
               target_schema,
               target_table,
               hist_table,
               table_seq,
               total_tables
        FROM fdw.log_snapshot_consolidation
        WHERE job_id = p_job_id
        ORDER BY table_seq ASC
    LOOP
        v_t0               := clock_timestamp();
        v_consolidation_id := r_tbl.consolidation_id;
        v_table_seq        := r_tbl.table_seq;
        v_hist_table       := r_tbl.hist_table;
        v_rows_new         := 0;
        v_rows_kept        := 0;
        v_ok_servers_cnt   := 0;
        v_stage_table      := pg_catalog.format('_stage_%s_%s', r_tbl.target_table, pg_catalog.pg_backend_pid());

        -- Garantizar que la tabla vigente exista físicamente antes de consolidar
        IF NOT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = r_tbl.target_schema
              AND c.relname = r_tbl.target_table
              AND c.relkind = 'r'
        ) THEN
            PERFORM fdw.fn_provision_target_table(p_id_target_table => r_tbl.id_target_table, p_verbose => FALSE);
        END IF;

        -- Construir lista de columnas de negocio
        SELECT string_agg(pg_catalog.format('%I', c.column_name), ', ' ORDER BY c.column_order)
        INTO v_data_cols
        FROM fdw.cat_target_columns c
        WHERE c.id_target_table = r_tbl.id_target_table
          AND lower(c.column_name) NOT IN ('id', 'ip_server', 'port', 'date_insert');

        -- Identificar servidores (ip_server, port) cuya ejecución completa para esta tabla terminó en status = 'OK'
        DROP TABLE IF EXISTS pg_temp.tmp_ok_servers;
        CREATE TEMP TABLE IF NOT EXISTS pg_temp.tmp_ok_servers (
            ip_server   INET        NOT NULL,
            port        INT         NOT NULL,
            min_start   TIMESTAMPTZ NOT NULL,
            PRIMARY KEY (ip_server, port)
        );


        INSERT INTO pg_temp.tmp_ok_servers (ip_server, port, min_start)
        SELECT jt.ip_server,
               jt.port,
               MIN(leq.start_time)
        FROM fdw.job_tasks jt
        JOIN fdw.cat_queries q      ON q.id_query  = jt.id_query
        JOIN fdw.log_exec_query leq ON leq.task_id = jt.task_id
        WHERE jt.job_id         = p_job_id
          AND jt.task_phase     = 'COLLECTION'
          AND q.id_target_table = r_tbl.id_target_table
        GROUP BY jt.ip_server, jt.port
        HAVING COUNT(*) FILTER (WHERE leq.status = 'OK') > 0
           AND COUNT(*) FILTER (WHERE leq.status <> 'OK') = 0
           AND COUNT(*) FILTER (WHERE jt.status <> 'SUCCESS') = 0;

        SELECT COUNT(*) INTO v_ok_servers_cnt FROM pg_temp.tmp_ok_servers;

        IF v_ok_servers_cnt = 0 THEN
            UPDATE fdw.log_snapshot_consolidation
            SET current_stage    = 'COMPLETED',
                ok_servers_cnt   = 0,
                started_at       = v_t0,
                stage_updated_at = clock_timestamp(),
                ended_at         = clock_timestamp(),
                error_msg        = 'Sin servidores con ejecución completa en status=OK para refrescar.'
            WHERE consolidation_id = v_consolidation_id;
            COMMIT;

            IF p_verbose THEN
                RAISE INFO '[SNAPSHOT %/%] %.% -> Omitida (0 servidores completos en OK en este job).',
                    v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table;
            END IF;
            CONTINUE;
        END IF;

        -- =========================================================================
        -- ETAPA 1/4: BUILDING_STAGE_NEW (Extraer hoy desde his_* hacia UNLOGGED)
        -- =========================================================================
        v_step_t0 := clock_timestamp();
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'BUILDING_STAGE_NEW',
            ok_servers_cnt   = v_ok_servers_cnt,
            started_at       = v_t0,
            stage_updated_at = v_step_t0
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% (Servidores OK: %) -> [1/4 BUILDING_STAGE_NEW] Cargando datos de hoy desde %.% en UNLOGGED...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table,
                v_ok_servers_cnt, r_tbl.target_schema, v_hist_table;
        END IF;

        EXECUTE pg_catalog.format('DROP TABLE IF EXISTS %I.%I;', r_tbl.target_schema, v_stage_table);
        EXECUTE pg_catalog.format(
            'CREATE UNLOGGED TABLE %I.%I (LIKE %I.%I INCLUDING DEFAULTS INCLUDING IDENTITY);',
            r_tbl.target_schema, v_stage_table, r_tbl.target_schema, r_tbl.target_table
        );

        v_sql := pg_catalog.format(
            'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
            'SELECT h.ip_server, h.port, %s, h.date_insert ' ||
            'FROM %I.%I h ' ||
            'JOIN pg_temp.tmp_ok_servers ok ' ||
            '  ON ok.ip_server = h.ip_server AND ok.port = h.port ' ||
            'WHERE h.date_insert >= ok.min_start;',
            r_tbl.target_schema, v_stage_table, v_data_cols,
            v_data_cols,
            r_tbl.target_schema, v_hist_table
        );
        EXECUTE v_sql;
        GET DIAGNOSTICS v_rows_new = ROW_COUNT;

        -- =========================================================================
        -- ETAPA 2/4: BUILDING_STAGE_KEPT (Preservar servidores no ejecutados hoy)
        -- =========================================================================
        v_step_t0 := clock_timestamp();
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'BUILDING_STAGE_KEPT',
            rows_new         = v_rows_new,
            stage_updated_at = v_step_t0
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% -> [2/4 BUILDING_STAGE_KEPT] Filas nuevas=% | Preservando servidores previos en UNLOGGED...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table, v_rows_new;
        END IF;

        v_sql := pg_catalog.format(
            'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
            'SELECT cur.ip_server, cur.port, %s, cur.date_insert ' ||
            'FROM %I.%I cur ' ||
            'WHERE NOT EXISTS (' ||
            '    SELECT 1 FROM pg_temp.tmp_ok_servers ok ' ||
            '    WHERE ok.ip_server = cur.ip_server AND ok.port = cur.port' ||
            ');',
            r_tbl.target_schema, v_stage_table, v_data_cols,
            v_data_cols,
            r_tbl.target_schema, r_tbl.target_table
        );
        EXECUTE v_sql;
        GET DIAGNOSTICS v_rows_kept = ROW_COUNT;

        -- =========================================================================
        -- ETAPA 3/4: SWAPPING_TRUNCATE (TRUNCATE + Carga atómica conservando OID)
        -- =========================================================================
        v_step_t0 := clock_timestamp();
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'SWAPPING_TRUNCATE',
            rows_kept        = v_rows_kept,
            stage_updated_at = v_step_t0
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% -> [3/4 SWAPPING_TRUNCATE] Filas conservadas=% | Ejecutando TRUNCATE + carga atómica (%) filas totales...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table,
                v_rows_kept, (v_rows_new + v_rows_kept);
        END IF;

        EXECUTE pg_catalog.format('TRUNCATE TABLE %I.%I RESTART IDENTITY;', r_tbl.target_schema, r_tbl.target_table);

        v_sql := pg_catalog.format(
            'INSERT INTO %I.%I (ip_server, port, %s, date_insert) ' ||
            'SELECT ip_server, port, %s, date_insert FROM %I.%I;',
            r_tbl.target_schema, r_tbl.target_table, v_data_cols,
            v_data_cols, r_tbl.target_schema, v_stage_table
        );
        EXECUTE v_sql;

        EXECUTE pg_catalog.format('DROP TABLE IF EXISTS %I.%I;', r_tbl.target_schema, v_stage_table);

        -- =========================================================================
        -- ETAPA 4/4: ANALYZING (Actualizar estadísticas del optimizador)
        -- =========================================================================
        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'ANALYZING',
            stage_updated_at = clock_timestamp()
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        IF p_verbose THEN
            RAISE INFO '[SNAPSHOT %/%] %.% -> [4/4 ANALYZING] Actualizando estadísticas de tabla vigente...',
                v_table_seq, v_total_tables, r_tbl.target_schema, r_tbl.target_table;
        END IF;

        EXECUTE pg_catalog.format('ANALYZE %I.%I;', r_tbl.target_schema, r_tbl.target_table);

        UPDATE fdw.log_snapshot_consolidation
        SET current_stage    = 'COMPLETED',
            stage_updated_at = clock_timestamp(),
            ended_at         = clock_timestamp()
        WHERE consolidation_id = v_consolidation_id;
        COMMIT;

        v_pct_overall := round((v_table_seq::NUMERIC / v_total_tables::NUMERIC) * 100.0, 2);

        IF p_verbose THEN
            RAISE INFO '[✓] [SNAPSHOT %/% | %%%] %.% consolidada -> Servidores OK: % | Nuevas: % | Conservadas: % | Duración: %',
                v_table_seq, v_total_tables, v_pct_overall,
                r_tbl.target_schema, r_tbl.target_table,
                v_ok_servers_cnt, v_rows_new, v_rows_kept, (clock_timestamp() - v_t0);
        END IF;
    END LOOP;

    IF p_verbose THEN
        RAISE INFO '=========================================================================';
        RAISE INFO '[✓] CONSOLIDACIÓN DE SNAPSHOTS FINALIZADA -> Job #% | Tablas procesadas: % | Duración total: %',
            p_job_id, v_total_tables, (clock_timestamp() - v_batch_t0);
        RAISE INFO '=========================================================================';
    END IF;
END;
$$;

REVOKE EXECUTE ON PROCEDURE fdw.sp_consolidate_current_snapshots(BIGINT, INT, BOOLEAN) FROM PUBLIC;

COMMENT ON PROCEDURE fdw.sp_consolidate_current_snapshots(BIGINT, INT, BOOLEAN) IS
'¿QUÉ HACE?: Refresca las tablas de fotografía vigente combinando los datos nuevos del job con los vigentes previos de otros servidores.
¿QUÉ RETORNA?: No retorna filas (PROCEDIMIENTO); actualiza las tablas vigentes, audita en fdw.log_snapshot_consolidation y muestra avance si p_verbose=TRUE.
FUNCIONAMIENTO: Construye el snapshot en una tabla UNLOGGED (0 WAL), reemplaza la tabla vigente con TRUNCATE + INSERT y ejecuta ANALYZE.
PARÁMETROS:
- p_job_id (BIGINT, obligatorio): ID del job en fdw.jobs a consolidar.
- p_id_target_table (INT, default NULL): NULL = Consolida todas las tablas exitosas del job | ID = Solo esa tabla destino.
- p_verbose (BOOLEAN, default FALSE): TRUE = Muestra progreso por etapa en consola | FALSE = Silencioso.';


-------- Instalacion de auditorias para tablas sencibles 
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_servers',              p_pk_col :='id_server',        p_events :='all');
-- SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_logins',               p_pk_col :='id_credential',    p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_queries',              p_pk_col :='id_query',         p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_target_columns',       p_pk_col :='id_column',        p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_target_tables',        p_pk_col :='id_target_table',  p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='config',                   p_pk_col :='id_config',        p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_dbms',                 p_pk_col :='id_dbms',          p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_query_schedules',      p_pk_col :='id_query_schedule',p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='fdw',   p_table :='cat_schedules',            p_pk_col :='id_schedule',      p_events :='all');
SELECT audit.pg_deploy_audit_dml( p_schema :='prttb', p_table :='ctl_partition_policy',     p_pk_col :='id_policy',        p_events :='all');
-- SELECT audit.pg_deploy_audit_dml( p_schema :='prttb', p_table :='log_partition_management', p_pk_col :='id_log',           p_events :='all');



COMMIT;
