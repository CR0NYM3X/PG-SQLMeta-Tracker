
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


