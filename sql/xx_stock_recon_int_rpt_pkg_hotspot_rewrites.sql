-- Targeted rewrites for the heaviest SQL/PLSQL hotspots in
-- XX_STOCK_RECON_INT_RPT_PKG.
--
-- These are package-body fragments meant to replace the corresponding
-- functions inside the existing package body.
--
-- Main goals:
--   1. restrict work to one SOA_FLOW_ID
--   2. replace row-by-row logic with set-based SQL
--   3. avoid repeated scans for COUNT(*)
--   4. pre-aggregate BI data to one latest row per business key


/* --------------------------------------------------------------------
   Fix correctness + reduce orphan cleanup cost
   -------------------------------------------------------------------- */
FUNCTION SRIR_delete_old_snapshots_2 (
    ORGANIZATION_CODE_P VARCHAR2,
    F_SNAPSHOT_DATE_P   VARCHAR2
) RETURN BOOLEAN
IS
    v_snapshot_date DATE;
BEGIN
    v_snapshot_date := TO_DATE(SUBSTR(F_SNAPSHOT_DATE_P, 1, 10), 'DD/MM/YYYY');

    -- Delete child rows first using the same predicate as the parent delete.
    DELETE FROM STG_STOCK_RECON_FINAL_ERR_TBL e
     WHERE EXISTS (
           SELECT 1
             FROM STG_STOCK_RECON_FINAL_TBL f
            WHERE f.STF_ID = e.STF_ID
              AND f.ORGANIZATION_CODE = ORGANIZATION_CODE_P
              AND (
                      (f.SNAPSHOT_TIMESTAMP LIKE '__/__/____%'
                       AND TO_DATE(SUBSTR(f.SNAPSHOT_TIMESTAMP, 1, 10), 'DD/MM/YYYY') < v_snapshot_date)
                   OR (f.SNAPSHOT_TIMESTAMP LIKE '____-__-__%'
                       AND TO_DATE(SUBSTR(f.SNAPSHOT_TIMESTAMP, 1, 10), 'YYYY-MM-DD') < v_snapshot_date)
                  )
     );

    DELETE FROM STG_STOCK_RECON_FINAL_TBL f
     WHERE f.ORGANIZATION_CODE = ORGANIZATION_CODE_P
       AND (
               (f.SNAPSHOT_TIMESTAMP LIKE '__/__/____%'
                AND TO_DATE(SUBSTR(f.SNAPSHOT_TIMESTAMP, 1, 10), 'DD/MM/YYYY') < v_snapshot_date)
            OR (f.SNAPSHOT_TIMESTAMP LIKE '____-__-__%'
                AND TO_DATE(SUBSTR(f.SNAPSHOT_TIMESTAMP, 1, 10), 'YYYY-MM-DD') < v_snapshot_date)
           );

    RETURN TRUE;

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in SRIR_delete_old_snapshots_2: ' || SQLCODE || ' - ' || SQLERRM
        );
END;


/* --------------------------------------------------------------------
   Scope validation to one flow and avoid COUNT(*) re-scan
   -------------------------------------------------------------------- */
FUNCTION srir_check_mandatory_field (
    p_soa_flow_id VARCHAR2
) RETURN BOOLEAN
IS
    l_rows_inserted PLS_INTEGER := 0;
BEGIN
    INSERT INTO stg_stock_recon_raw_errors_tbl
    (
        str_id,
        error_code,
        error_criticality,
        error_explanation,
        error_details,
        soa_flow_id,
        filename_raw
    )
    SELECT
        r.str_id,
        'LOAD_JSON_INVALID_FORMAT',
        'CRITICAL_ERROR',
        'JSON format error',
        RTRIM(
              CASE WHEN r.filename_raw IS NULL THEN 'FILENAME;' END
           || CASE WHEN r.snapshot_timestamp_ext_raw IS NULL THEN 'SNAPSHOT_TIMESTAMP_EXT_RAW;' END
           || CASE WHEN r.site_code_raw IS NULL THEN 'SITE_CODE_RAW;' END
           || CASE WHEN r.site_type_raw IS NULL THEN 'SITE_TYPE_RAW;' END
           || CASE WHEN r.subinventory_raw IS NULL THEN 'SUBINVENTORY_RAW;' END
           || CASE WHEN r.quantity_ext_raw IS NULL THEN 'QUANTITY_EXT_RAW;' END,
           ';'
        ),
        r.soa_flow_id,
        r.filename_raw
    FROM stg_stock_recon_raw_tbl r
    WHERE r.status = 'NEW'
      AND r.soa_flow_id = p_soa_flow_id
      AND (
             r.filename_raw IS NULL
          OR r.snapshot_timestamp_ext_raw IS NULL
          OR r.site_code_raw IS NULL
          OR r.site_type_raw IS NULL
          OR r.subinventory_raw IS NULL
          OR r.quantity_ext_raw IS NULL
      );

    l_rows_inserted := SQL%ROWCOUNT;
    RETURN (l_rows_inserted > 0);

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in srir_check_mandatory_field: '
            || SQLCODE || ' - ' || SQLERRM
        );
END;


FUNCTION srir_validate_timestamp (
    p_soa_flow_id VARCHAR2
) RETURN BOOLEAN
IS
    l_rows_inserted PLS_INTEGER := 0;
BEGIN
    INSERT INTO stg_stock_recon_raw_errors_tbl
    (
        str_id,
        error_code,
        error_criticality,
        error_explanation,
        error_details,
        soa_flow_id,
        filename_raw
    )
    SELECT
        r.str_id,
        'LOAD_JSON_INVALID_TS_DATA',
        'CRITICAL_ERROR',
        'snapshotDate is not a valid timestamp',
        CASE
            WHEN r.snapshot_timestamp_ext_raw IS NULL
                THEN 'SNAPSHOT_TIMESTAMP_EXT_RAW is NULL'
            WHEN NOT REGEXP_LIKE(
                     r.snapshot_timestamp_ext_raw,
                     '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
                 )
                THEN 'SNAPSHOT_TIMESTAMP_EXT_RAW - invalid format'
        END,
        r.soa_flow_id,
        r.filename_raw
    FROM stg_stock_recon_raw_tbl r
    WHERE r.status = 'NEW'
      AND r.soa_flow_id = p_soa_flow_id
      AND (
             r.snapshot_timestamp_ext_raw IS NULL
          OR NOT REGEXP_LIKE(
                 r.snapshot_timestamp_ext_raw,
                 '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
             )
      );

    l_rows_inserted := SQL%ROWCOUNT;

    IF l_rows_inserted > 0 THEN
        UPDATE stg_stock_recon_raw_tbl r
           SET r.status = 'ERROR_RAW'
         WHERE r.status = 'NEW'
           AND r.soa_flow_id = p_soa_flow_id
           AND EXISTS (
                   SELECT 1
                     FROM stg_stock_recon_raw_errors_tbl e
                    WHERE e.str_id = r.str_id
                      AND e.soa_flow_id = p_soa_flow_id
                      AND e.error_code = 'LOAD_JSON_INVALID_TS_DATA'
               );
    END IF;

    RETURN (l_rows_inserted > 0);

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in srir_validate_timestamp: '
            || SQLCODE || ' - ' || SQLERRM
        );
END;


FUNCTION srir_validate_quantity (
    p_soa_flow_id VARCHAR2
) RETURN BOOLEAN
IS
    l_rows_inserted PLS_INTEGER := 0;
BEGIN
    INSERT INTO stg_stock_recon_raw_errors_tbl
    (
        str_id,
        error_code,
        error_criticality,
        error_explanation,
        error_details,
        soa_flow_id,
        filename_raw
    )
    SELECT
        r.str_id,
        'LOAD_JSON_INVALID_QUANTITY_DATA',
        'CRITICAL_ERROR',
        'quantity is not a valid integer, positive or negative or 0',
        CASE
            WHEN r.quantity_ext_raw IS NULL
                THEN 'QUANTITY_EXT_RAW is NULL'
            WHEN NOT REGEXP_LIKE(TO_CHAR(r.quantity_ext_raw), '^[-+]?\d+$')
                THEN 'QUANTITY_EXT_RAW is not a valid integer'
        END,
        r.soa_flow_id,
        r.filename_raw
    FROM stg_stock_recon_raw_tbl r
    WHERE r.status = 'NEW'
      AND r.soa_flow_id = p_soa_flow_id
      AND (
             r.quantity_ext_raw IS NULL
          OR NOT REGEXP_LIKE(TO_CHAR(r.quantity_ext_raw), '^[-+]?\d+$')
      );

    l_rows_inserted := SQL%ROWCOUNT;

    IF l_rows_inserted > 0 THEN
        UPDATE stg_stock_recon_raw_tbl r
           SET r.status = 'ERROR_RAW'
         WHERE r.status = 'NEW'
           AND r.soa_flow_id = p_soa_flow_id
           AND EXISTS (
                   SELECT 1
                     FROM stg_stock_recon_raw_errors_tbl e
                    WHERE e.str_id = r.str_id
                      AND e.soa_flow_id = p_soa_flow_id
                      AND e.error_code = 'LOAD_JSON_INVALID_QUANTITY_DATA'
               );
    END IF;

    RETURN (l_rows_inserted > 0);

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in srir_validate_quantity: '
            || SQLCODE || ' - ' || SQLERRM
        );
END;


FUNCTION srir_validate_item (
    p_soa_flow_id VARCHAR2
) RETURN BOOLEAN
IS
    l_rows_inserted PLS_INTEGER := 0;
BEGIN
    INSERT INTO stg_stock_recon_raw_errors_tbl
    (
        str_id,
        error_code,
        error_criticality,
        error_explanation,
        error_details,
        soa_flow_id,
        filename_raw
    )
    SELECT
        r.str_id,
        'LOAD_JSON_INVALID_ITEM_DATA',
        'CRITICAL_ERROR',
        'shortCode OR ean must be filled',
        'ITEM_NUMBER_RAW and EAN_RAW are both empty',
        r.soa_flow_id,
        r.filename_raw
    FROM stg_stock_recon_raw_tbl r
    WHERE r.status = 'NEW'
      AND r.soa_flow_id = p_soa_flow_id
      AND r.item_number_raw IS NULL
      AND r.ean_raw IS NULL;

    l_rows_inserted := SQL%ROWCOUNT;

    IF l_rows_inserted > 0 THEN
        UPDATE stg_stock_recon_raw_tbl r
           SET r.status = 'ERROR_RAW'
         WHERE r.status = 'NEW'
           AND r.soa_flow_id = p_soa_flow_id
           AND r.item_number_raw IS NULL
           AND r.ean_raw IS NULL;
    END IF;

    RETURN (l_rows_inserted > 0);

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in srir_validate_item: '
            || SQLCODE || ' - ' || SQLERRM
        );
END;


/* --------------------------------------------------------------------
   Replace row-by-row reverse mapping loop with one UPDATE
   -------------------------------------------------------------------- */
FUNCTION srir_reverse_mapping_val (
    p_soa_flow_id         VARCHAR2,
    p_profileOptionValue  VARCHAR2,
    p_OrgCode             VARCHAR2,
    p_startDate           VARCHAR2,
    p_endDate             VARCHAR2,
    ORGANIZATION_CODE_P   VARCHAR2
) RETURN BOOLEAN
IS
    l_start_date DATE;
    l_end_date   DATE;
BEGIN
    l_start_date := CASE WHEN p_startDate IS NOT NULL THEN TO_DATE(p_startDate, 'YYYY-MM-DD') END;
    l_end_date   := CASE WHEN p_endDate   IS NOT NULL THEN TO_DATE(p_endDate,   'YYYY-MM-DD') END;

    UPDATE stg_stock_recon_raw_tbl r
       SET r.organization_code_calc = r.site_code_raw
     WHERE r.status = 'TRANSFERRED_TO_STF_TABLE'
       AND r.subinventory_locator_calc IS NULL
       AND r.organization_code_calc IS NOT NULL
       AND r.organization_code_calc = ORGANIZATION_CODE_P
       AND r.soa_flow_id = p_soa_flow_id
       AND (l_start_date IS NULL
            OR TO_DATE(SUBSTR(r.snapshot_date_calc, 1, 10), 'DD/MM/YYYY') >= l_start_date)
       AND (l_end_date IS NULL
            OR TO_DATE(SUBSTR(r.snapshot_date_calc, 1, 10), 'DD/MM/YYYY') <= l_end_date)
       AND EXISTS (
               SELECT 1
                 FROM stg_stock_recon_final_tbl f
                WHERE f.organization_code = r.organization_code_calc
                  AND f.subinventory_locator IS NULL
                  AND f.soa_flow_id = p_soa_flow_id
                  AND f.organization_code = ORGANIZATION_CODE_P
                  AND f.status = 'REVERSE_MAPPING_PENDING'
           );

    RETURN TRUE;

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in srir_reverse_mapping_val: ' || SQLCODE || ' - ' || SQLERRM
        );
END;


/* --------------------------------------------------------------------
   Precompute latest BI row per business key once
   -------------------------------------------------------------------- */
FUNCTION SRIR_update_matched_rows (
    ORGANIZATION_CODE_P VARCHAR2,
    F_SNAPSHOT_DATE_P   VARCHAR2,
    SOA_FLOW_ID         VARCHAR2
) RETURN BOOLEAN
IS
    p_soa_flow_id VARCHAR2(255) := SOA_FLOW_ID;
BEGIN
    MERGE INTO STG_STOCK_RECON_FINAL_TBL f
    USING (
        WITH latest_bi AS (
            SELECT
                bi.organization_code,
                bi.subinventory_name,
                NVL(bi.subinventory_locator, '~')   AS locator_key,
                NVL(bi.stockable_item_number, '~')  AS item_key,
                bi.soa_flow_id,
                MAX(bi.snapshot_timestamp_erp)
                    KEEP (DENSE_RANK LAST ORDER BY bi.snapshot_timestamp_erp) AS snapshot_timestamp_erp,
                MAX(bi.quantity_erp)
                    KEEP (DENSE_RANK LAST ORDER BY bi.snapshot_timestamp_erp) AS quantity_erp
            FROM STG_STOCK_RECON_BI_TBL bi
            WHERE bi.soa_flow_id = p_soa_flow_id
              AND bi.organization_code = ORGANIZATION_CODE_P
            GROUP BY
                bi.organization_code,
                bi.subinventory_name,
                NVL(bi.subinventory_locator, '~'),
                NVL(bi.stockable_item_number, '~'),
                bi.soa_flow_id
        )
        SELECT
            f.rowid AS rid,
            bi.snapshot_timestamp_erp,
            bi.quantity_erp,
            (TO_NUMBER(bi.quantity_erp) - f.quantity_ext) AS quantity_erp_less_ext
        FROM STG_STOCK_RECON_FINAL_TBL f
        JOIN latest_bi bi
          ON bi.organization_code = f.organization_code
         AND bi.subinventory_name = f.subinventory_name
         AND bi.locator_key = NVL(f.subinventory_locator, '~')
         AND bi.item_key = NVL(f.stockable_item_number, '~')
         AND bi.soa_flow_id = f.soa_flow_id
        WHERE f.status = 'NEW'
          AND f.soa_flow_id = p_soa_flow_id
          AND f.organization_code = ORGANIZATION_CODE_P
    ) src
    ON (f.rowid = src.rid)
    WHEN MATCHED THEN UPDATE SET
        f.snapshot_timestamp_erp = src.snapshot_timestamp_erp,
        f.quantity_erp = src.quantity_erp,
        f.quantity_erp_less_ext = src.quantity_erp_less_ext,
        f.source_systems = 'ERP-EXT',
        f.status = 'REVERSE_MAPPING_PENDING';

    RETURN TRUE;

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20001,
            'Error in SRIR_update_matched_rows: ' || SQLCODE || ' - ' || SQLERRM
        );
END;


FUNCTION SRIR_insert_bi_only_rows (
    ORGANIZATION_CODE_P VARCHAR2,
    F_SNAPSHOT_DATE_P   VARCHAR2,
    SOA_FLOW_ID         VARCHAR2
) RETURN BOOLEAN
IS
    p_soa_flow_id VARCHAR2(255) := SOA_FLOW_ID;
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
    WITH latest_bi AS (
        SELECT
            bi.organization_code,
            bi.subinventory_name,
            bi.subinventory_locator,
            bi.network,
            bi.channel,
            bi.stockable_item_number,
            bi.stockable_ean,
            bi.stockable_item_desc,
            bi.soa_flow_id,
            MAX(bi.snapshot_timestamp_erp)
                KEEP (DENSE_RANK LAST ORDER BY bi.snapshot_timestamp_erp) AS snapshot_timestamp_erp,
            MAX(bi.quantity_erp)
                KEEP (DENSE_RANK LAST ORDER BY bi.snapshot_timestamp_erp) AS quantity_erp,
            MAX(NVL(bi.site_type, 'Warehouse'))
                KEEP (DENSE_RANK LAST ORDER BY bi.snapshot_timestamp_erp) AS site_type
        FROM STG_STOCK_RECON_BI_TBL bi
        WHERE bi.soa_flow_id = p_soa_flow_id
          AND bi.organization_code = ORGANIZATION_CODE_P
        GROUP BY
            bi.organization_code,
            bi.subinventory_name,
            bi.subinventory_locator,
            bi.network,
            bi.channel,
            bi.stockable_item_number,
            bi.stockable_ean,
            bi.stockable_item_desc,
            bi.soa_flow_id
    )
    SELECT
        STG_STOCK_RECON_FINAL_S.NEXTVAL,
        F_SNAPSHOT_DATE_P,
        bi.snapshot_timestamp_erp,
        bi.organization_code,
        bi.subinventory_name,
        bi.subinventory_locator,
        bi.network,
        bi.channel,
        'N',
        bi.stockable_item_number,
        bi.stockable_ean,
        bi.stockable_item_desc,
        bi.quantity_erp,
        0,
        bi.quantity_erp,
        'NONE',
        'ERP',
        'REVERSE_MAPPING_PENDING',
        bi.soa_flow_id,
        bi.site_type,
        bi.site_type
    FROM latest_bi bi
    LEFT JOIN STG_STOCK_RECON_FINAL_TBL f
      ON f.soa_flow_id = bi.soa_flow_id
     AND f.organization_code = bi.organization_code
     AND f.subinventory_name = bi.subinventory_name
     AND NVL(f.subinventory_locator, '~') = NVL(bi.subinventory_locator, '~')
     AND NVL(f.stockable_item_number, '~') = NVL(bi.stockable_item_number, '~')
    WHERE f.stf_id IS NULL;

    RETURN TRUE;

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20002,
            'Error in SRIR_insert_bi_only_rows: ' || SQLCODE || ' - ' || SQLERRM
        );
END;


FUNCTION SRIR_update_final_only_rows (
    ORGANIZATION_CODE_P VARCHAR2,
    F_SNAPSHOT_DATE_P   VARCHAR2,
    SOA_FLOW_ID         VARCHAR2
) RETURN BOOLEAN
IS
    p_soa_flow_id     VARCHAR2(255) := SOA_FLOW_ID;
    l_max_bi_snapshot STG_STOCK_RECON_BI_TBL.SNAPSHOT_TIMESTAMP_ERP%TYPE;
BEGIN
    SELECT MAX(bi.snapshot_timestamp_erp)
      INTO l_max_bi_snapshot
      FROM STG_STOCK_RECON_BI_TBL bi
     WHERE bi.soa_flow_id = p_soa_flow_id
       AND bi.organization_code = ORGANIZATION_CODE_P;

    UPDATE STG_STOCK_RECON_FINAL_TBL f
       SET f.snapshot_timestamp_erp = l_max_bi_snapshot,
           f.quantity_erp = 0,
           f.quantity_erp_less_ext = (0 - f.quantity_ext),
           f.source_systems = 'EXT',
           f.status = 'REVERSE_MAPPING_PENDING'
     WHERE f.soa_flow_id = p_soa_flow_id
       AND f.organization_code = ORGANIZATION_CODE_P
       AND f.status = 'NEW'
       AND NOT EXISTS (
               SELECT 1
                 FROM STG_STOCK_RECON_BI_TBL bi
                WHERE bi.soa_flow_id = f.soa_flow_id
                  AND bi.organization_code = f.organization_code
                  AND bi.subinventory_name = f.subinventory_name
                  AND NVL(bi.subinventory_locator, '~') = NVL(f.subinventory_locator, '~')
                  AND NVL(bi.stockable_item_number, '~') = NVL(f.stockable_item_number, '~')
           );

    RETURN TRUE;

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20003,
            'Error in SRIR_update_final_only_rows: ' || SQLCODE || ' - ' || SQLERRM
        );
END;


/* --------------------------------------------------------------------
   Replace quadratic duplicate-file cleanup with analytic delete
   -------------------------------------------------------------------- */
FUNCTION SRIR_CleanupDupFiles (
    p_soa_flow_id IN VARCHAR2
) RETURN BOOLEAN
IS
BEGIN
    DELETE FROM STG_STOCK_RECON_RAW_TBL
     WHERE rowid IN (
           SELECT rid
             FROM (
                 SELECT
                     r.rowid AS rid,
                     ROW_NUMBER() OVER (
                         PARTITION BY
                             r.soa_flow_id,
                             CASE
                                 WHEN LENGTH(r.filename_raw) > 20
                                     THEN SUBSTR(r.filename_raw, 1, LENGTH(r.filename_raw) - 20)
                                 ELSE r.filename_raw
                             END
                         ORDER BY
                             CASE
                                 WHEN LENGTH(r.filename_raw) >= 18
                                     THEN SUBSTR(r.filename_raw, LENGTH(r.filename_raw) - 18, 14)
                             END DESC,
                             r.filename_raw DESC
                     ) AS rn
                 FROM STG_STOCK_RECON_RAW_TBL r
                 WHERE r.soa_flow_id = p_soa_flow_id
             )
            WHERE rn > 1
     );

    RETURN TRUE;

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(
            -20004,
            'Error in SRIR_CleanupDupFiles: ' || SQLERRM
        );
END;
