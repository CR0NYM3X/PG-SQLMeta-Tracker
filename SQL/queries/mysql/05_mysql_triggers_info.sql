SET fdw.vault_key = '<TU_LLAVE_MAESTRA>';

DO $$
DECLARE
    v_qids INT[];
BEGIN
    SELECT array_agg(id_query) INTO v_qids
    FROM fdw.cat_queries
    WHERE query_name = 'mysql_triggers_info';

    CALL fdw.sp_orchestrate_remote_tasks(
        p_server_ids            => ARRAY[2348],
        p_query_ids             => v_qids,
        p_max_workers           => 2,
        p_require_healthy       => TRUE,
        p_consolidate_snapshots => TRUE,
        p_verbose               => TRUE
    );
END $$;

-- Verificación de triggers recolectados y su definer
SELECT ip_server,
       trigger_schema,
       trigger_name,
       event_object_table,
       action_timing,
       event_manipulation,
       definer,
       created
FROM mysql.triggers_info
ORDER BY trigger_schema, event_object_table, trigger_name;
