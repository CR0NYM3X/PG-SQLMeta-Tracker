-- =========================================================================================
-- 1. PARÁMETROS DE lab.sql (CONCURRENCIA Y RANURAS DE WORKERS)
-- =========================================================================================
ALTER SYSTEM SET max_worker_processes = 64;             -- Techo global de procesos en segundo plano del motor (debe ser > pg_background.max_workers + parallel workers).
ALTER SYSTEM SET max_parallel_workers = 24;             -- Máximo de workers del pool global que pueden usarse para consultas paralelas.
ALTER SYSTEM SET max_parallel_workers_per_gather = 4;   -- Máximo de workers paralelos permitidos por cada consulta individual (evita que una query acapare el pool).
ALTER SYSTEM SET pg_background.max_workers = 200;       -- Tope de workers asíncronos de la extensión pg_background (ajustar <= max_worker_processes para no saturar ranuras).

-- =========================================================================================
-- 2. CONEXIONES Y BLOQUEOS PARA PARTICIONAMIENTO MASIVO (prttb.*)
-- =========================================================================================
ALTER SYSTEM SET max_connections = 400;                 -- Límite total de conexiones simultáneas (soporta ráfagas de workers + conexiones FDW locales).
ALTER SYSTEM SET superuser_reserved_connections = 5;    -- Ranuras reservadas exclusivamente para superusuarios en caso de saturación de conexiones.
ALTER SYSTEM SET max_locks_per_transaction = 512;       -- Amplía la tabla de bloqueos en memoria compartida para operar sobre múltiples particiones y tablas foráneas sin error.

-- =========================================================================================
-- 3. MEMORIA Y PLANIFICADOR DE ALTO RENDIMIENTO (RAM + NVMe/SSD)
-- =========================================================================================
ALTER SYSTEM SET shared_buffers = '8GB';                -- Memoria compartida dedicada a cachear catálogos (fdw.*, pg_class) y páginas de datos calientes (25% RAM).
ALTER SYSTEM SET effective_cache_size = '24GB';         -- Estimación de RAM total disponible para caché (shared_buffers + SO) para que el planificador prefiera índices (75% RAM).
ALTER SYSTEM SET work_mem = '64MB';                     -- Memoria por operación de ordenamiento/hash en RAM (evita archivos temporales en disco al consolidar snapshots).
ALTER SYSTEM SET maintenance_work_mem = '1GB';          -- Memoria para tareas de mantenimiento (VACUUM, creación de índices y particiones a máxima velocidad).
ALTER SYSTEM SET random_page_cost = 1.1;                -- Reduce el costo de lectura aleatoria para discos SSD/NVMe, incentivando el uso de Index Scans.
ALTER SYSTEM SET effective_io_concurrency = 200;        -- Cantidad de operaciones de I/O concurrentes que el motor puede despachar en paralelo al almacenamiento SSD/NVMe.
ALTER SYSTEM SET parallel_tuple_cost = 0.01;            -- Reduce el costo estimado de transferir filas entre workers paralelos para acelerar escaneos masivos.
ALTER SYSTEM SET parallel_setup_cost = 100;             -- Reduce el costo inicial para lanzar workers paralelos, activando paralelismo en consultas medianas y grandes.

-- =========================================================================================
-- 4. VELOCIDAD DE COLAS, WAL Y CHECKPOINTS SIN CUELLOS DE I/O
-- =========================================================================================
ALTER SYSTEM SET synchronous_commit = 'off';            -- Permite confirmar transacciones de cola/telemetría sin esperar el fsync físico a disco (multiplica 3x-5x el throughput).
ALTER SYSTEM SET max_wal_size = '8GB';                  -- Tamaño máximo de WAL antes de disparar un checkpoint (absorbe ráfagas de carga sin frenar escrituras).
ALTER SYSTEM SET min_wal_size = '2GB';                  -- Espacio mínimo de archivos WAL reciclados listos para reutilizarse sin costo de creación en disco.
ALTER SYSTEM SET checkpoint_completion_target = 0.9;    -- Distribuye la escritura del checkpoint a lo largo del 90% del intervalo para evitar picos de I/O.
ALTER SYSTEM SET wal_buffers = '64MB';                  -- Búfer en RAM para registros WAL antes de escribirse a disco (evita contención en inserciones masivas concurrentes).

-- =========================================================================================
-- 5. AUTOVACUUM AGRESIVO PARA CATÁLOGOS FDW Y TABLAS DE ALTA ROTACIÓN
-- =========================================================================================
ALTER SYSTEM SET autovacuum = 'on';                     -- Activa el demonio automático de limpieza de tuplas muertas y actualización de estadísticas.
ALTER SYSTEM SET autovacuum_max_workers = 6;            -- Número máximo de workers de autovacuum limpiando tablas en paralelo.
ALTER SYSTEM SET autovacuum_naptime = '10s';            -- Frecuencia con la que autovacuum despierta a revisar tablas (ideal para colas y catálogos FDW de alta rotación).
ALTER SYSTEM SET autovacuum_vacuum_scale_factor = 0.02; -- Dispara VACUUM cuando cambia apenas el 2% de la tabla (evita bloat en pg_attribute y colas).
ALTER SYSTEM SET autovacuum_analyze_scale_factor = 0.01;-- Dispara ANALYZE cuando cambia el 1% de la tabla para mantener estadísticas frescas del optimizador.
ALTER SYSTEM SET autovacuum_vacuum_cost_limit = 2000;   -- Aumenta el presupuesto de I/O de autovacuum para que limpie tablas pesadas 10x más rápido.

-- =========================================================================================
-- 6. ESTABILIDAD DE RED Y LIBERACIÓN DE SESIONES COLGADAS
-- =========================================================================================
ALTER SYSTEM SET tcp_keepalives_idle = 30;              -- Segundos de inactividad antes de enviar sonda TCP para detectar servidores remotos caídos.
ALTER SYSTEM SET tcp_keepalives_interval = 10;          -- Segundos entre reintentos de sonda TCP cuando el nodo remoto no responde.
ALTER SYSTEM SET tcp_keepalives_count = 3;              -- Número de sondas fallidas antes de cortar una conexión remota muerta (~60s total en lugar de 2 horas).
ALTER SYSTEM SET idle_in_transaction_session_timeout = '5min'; -- Cancela sesiones que queden abiertas sin hacer nada dentro de una transacción, liberando bloqueos.

-- Nota: Los bloques 1, 2 y shared_buffers requieren reinicio del servicio PostgreSQL:
-- sudo systemctl restart postgresql-16  (o la versión instalada en tu nodo central)
SELECT pg_reload_conf();