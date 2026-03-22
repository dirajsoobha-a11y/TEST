-- Optimized rewrite and indexing notes for
-- XX_STOCK_RECON_INT_RPT_PKG.srir_upd_subinventory_mapping
--
-- Why this shape performs better than the original:
-- 1) The original MERGE reads STG_STOCK_RECON_RAW_TBL twice:
--    - once inside USING to build ROWID values
--    - once again as the MERGE target
--    This rewrite uses SRIR_SUBINVENTORIES_TMP_TBL as the source, so Oracle
--    can join into the target directly instead of self-scanning the target.
-- 2) The anti-join to STG_STOCK_RECON_FINAL_ERR_TBL is preserved as
--    NOT EXISTS, which the optimizer can efficiently transform when the error
--    table has the right composite index.
-- 3) The hard-coded PARALLEL(8) hint is removed. Parallel query should be
--    enabled only when batch volume is large enough to justify PX overhead.
--
-- Recommended package-body implementation
FUNCTION srir_upd_subinventory_mapping (
    p_soa_flow_id    IN NUMBER,
    p_status_records IN VARCHAR2
) RETURN BOOLEAN IS
BEGIN
    MERGE
      INTO stg_stock_recon_raw_tbl r
      USING (
            SELECT
                sub.secondary_inventory_name,
                sub.organization_id,
                sub.reseau_distribution,
                sub.canal_distribution,
                sub.type_site
              FROM srir_subinventories_tmp_tbl sub
             WHERE sub.soa_flow_id = p_soa_flow_id
           ) sub
         ON (    r.soa_flow_id            = p_soa_flow_id
             AND r.status                 = p_status_records
             AND r.subinventory_name_calc = sub.secondary_inventory_name
             AND r.organization_code_calc = sub.organization_id)
    WHEN MATCHED THEN
        UPDATE SET
            r.network_calc   = sub.reseau_distribution,
            r.channel_calc   = sub.canal_distribution,
            r.site_type_calc = NVL(r.site_type_raw, sub.type_site),
            r.status         = 'MAPPING_SUBINV_OK'
        WHERE NOT EXISTS (
            SELECT 1
              FROM stg_stock_recon_final_err_tbl e
             WHERE e.soa_flow_id = r.soa_flow_id
               AND e.stf_id      = r.str_id
        );

    RETURN TRUE;
EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20027,
            'srir_upd_subinventory_mapping Error: ' || SQLERRM
        );
END srir_upd_subinventory_mapping;
/

-- Recommended indexes
--
-- 1) Drives the target-side filter and join for this function.
CREATE INDEX idx_ssr_raw_flow_status_subinv_org
    ON stg_stock_recon_raw_tbl (
        soa_flow_id,
        status,
        subinventory_name_calc,
        organization_code_calc
    );
/

-- 2) Supports the source-side lookup from the mapping table.
CREATE INDEX idx_srir_subinv_tmp_flow_inv_org
    ON srir_subinventories_tmp_tbl (
        soa_flow_id,
        secondary_inventory_name,
        organization_id
    );
/

-- 3) Supports the anti-join against rows already flagged as errors.
CREATE INDEX idx_ssr_final_err_flow_stf
    ON stg_stock_recon_final_err_tbl (
        soa_flow_id,
        stf_id
    );
/

-- Optional but recommended when business rules allow only one mapping row per
-- flow / subinventory / organization. Enforcing this also prevents ORA-30926
-- during MERGE when the source produces duplicate matches.
--
-- CREATE UNIQUE INDEX uk_srir_subinv_tmp_flow_inv_org
--     ON srir_subinventories_tmp_tbl (
--         soa_flow_id,
--         secondary_inventory_name,
--         organization_id
--     );
-- /

-- Additional tuning notes
-- - If transactional rules allow it, keep COMMIT / ROLLBACK outside the
--   function. Letting the caller control the transaction is usually better for
--   concurrency and avoids partial commits inside package workflows.
-- - Refresh table and index statistics after bulk-loading these staging tables
--   before comparing execution plans.
-- - If SOA_FLOW_ID is the main batch key across the wider reconciliation flow
--   and the tables are very large, partitioning by SOA_FLOW_ID or load date may
--   provide a larger gain than adding more wide indexes.
