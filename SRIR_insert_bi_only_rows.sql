/*
 * Optimized version of SRIR_insert_bi_only_rows.
 *
 * Main changes:
 * 1. Filter the BI source only once for the requested flow/org.
 * 2. Reduce the FINAL table lookup to the same flow/org before joining.
 * 3. Use an anti-join pattern that is easier to reason about and tune.
 *
 * Recommended supporting indexes for the largest performance gain:
 *
 *   CREATE INDEX IX_SRIR_BI_FLOW_ORG
 *       ON STG_STOCK_RECON_BI_TBL (SOA_FLOW_ID, ORGANIZATION_CODE);
 *
 *   CREATE INDEX IX_SRIR_FINAL_MATCH
 *       ON STG_STOCK_RECON_FINAL_TBL (
 *           SOA_FLOW_ID,
 *           ORGANIZATION_CODE,
 *           SUBINVENTORY_NAME,
 *           NVL(SUBINVENTORY_LOCATOR, '~'),
 *           NVL(STOCKABLE_ITEM_NUMBER, '~')
 *       );
 */
CREATE OR REPLACE FUNCTION SRIR_insert_bi_only_rows (
    organization_code_p IN VARCHAR2,
    f_snapshot_date_p   IN VARCHAR2,
    soa_flow_id_p       IN VARCHAR2
) RETURN BOOLEAN
IS
BEGIN
    INSERT INTO STG_STOCK_RECON_FINAL_TBL (
        STF_ID,
        SNAPSHOT_TIMESTAMP,
        SNAPSHOT_TIMESTAMP_ERP,
        ORGANIZATION_CODE,
        SUBINVENTORY_NAME,
        SUBINVENTORY_LOCATOR,
        NETWORK,
        CHANNEL,
        IS_RAW_ITEM_VIRTUAL,
        STOCKABLE_ITEM_NUMBER,
        STOCKABLE_EAN,
        STOCKABLE_ITEM_DESC,
        QUANTITY_ERP,
        QUANTITY_EXT,
        QUANTITY_ERP_LESS_EXT,
        REFERENCE_FILENAME,
        SOURCE_SYSTEMS,
        STATUS,
        SOA_FLOW_ID,
        SITE_TYPE_RAW,
        SITE_TYPE
    )
    WITH bi_source AS (
        SELECT bi.SNAPSHOT_TIMESTAMP_ERP,
               bi.ORGANIZATION_CODE,
               bi.SUBINVENTORY_NAME,
               bi.SUBINVENTORY_LOCATOR,
               bi.NETWORK,
               bi.CHANNEL,
               bi.STOCKABLE_ITEM_NUMBER,
               bi.STOCKABLE_EAN,
               bi.STOCKABLE_ITEM_DESC,
               bi.QUANTITY_ERP,
               bi.SOA_FLOW_ID,
               bi.SITE_TYPE
          FROM STG_STOCK_RECON_BI_TBL bi
         WHERE bi.SOA_FLOW_ID = soa_flow_id_p
           AND bi.ORGANIZATION_CODE = organization_code_p
    ),
    final_keys AS (
        SELECT f.SOA_FLOW_ID,
               f.ORGANIZATION_CODE,
               f.SUBINVENTORY_NAME,
               NVL(f.SUBINVENTORY_LOCATOR, '~') AS SUBINVENTORY_LOCATOR_KEY,
               NVL(f.STOCKABLE_ITEM_NUMBER, '~') AS STOCKABLE_ITEM_NUMBER_KEY
          FROM STG_STOCK_RECON_FINAL_TBL f
         WHERE f.SOA_FLOW_ID = soa_flow_id_p
           AND f.ORGANIZATION_CODE = organization_code_p
    )
    SELECT STG_STOCK_RECON_FINAL_S.NEXTVAL,
           f_snapshot_date_p,
           bi.SNAPSHOT_TIMESTAMP_ERP,
           bi.ORGANIZATION_CODE,
           bi.SUBINVENTORY_NAME,
           bi.SUBINVENTORY_LOCATOR,
           bi.NETWORK,
           bi.CHANNEL,
           'N',
           bi.STOCKABLE_ITEM_NUMBER,
           bi.STOCKABLE_EAN,
           bi.STOCKABLE_ITEM_DESC,
           bi.QUANTITY_ERP,
           0,
           bi.QUANTITY_ERP,
           'NONE',
           'ERP',
           'REVERSE_MAPPING_PENDING',
           soa_flow_id_p,
           NVL(bi.SITE_TYPE, 'Warehouse'),
           NVL(bi.SITE_TYPE, 'Warehouse')
      FROM bi_source bi
      LEFT JOIN final_keys f
        ON f.SOA_FLOW_ID = bi.SOA_FLOW_ID
       AND f.ORGANIZATION_CODE = bi.ORGANIZATION_CODE
       AND f.SUBINVENTORY_NAME = bi.SUBINVENTORY_NAME
       AND f.SUBINVENTORY_LOCATOR_KEY = NVL(bi.SUBINVENTORY_LOCATOR, '~')
       AND f.STOCKABLE_ITEM_NUMBER_KEY = NVL(bi.STOCKABLE_ITEM_NUMBER, '~')
     WHERE f.SOA_FLOW_ID IS NULL;

    RETURN TRUE;
EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20002,
            'Error in SRIR_insert_bi_only_rows: ' || SQLCODE || ' - ' || SQLERRM
        );
END;
/
