# Stock Reconciliation SQL Performance Review

## Scope

Static review of the provided `XX_STOCK_RECON_INT_RPT_PKG` package body, with emphasis on Oracle execution-plan risk, DML volume, SOA Database Adapter behavior, and rewrite opportunities for the hottest functions.

This review assumes:

- staging tables are large and shared by multiple SOA flows
- the package is invoked synchronously from Oracle SOA / Database Adapter
- `SOA_FLOW_ID` is the main unit of work
- the package must remain mostly set-based and database-driven

## Executive summary

The package has four dominant performance problems:

1. **Several validation functions scan all `NEW` rows across the whole table instead of one `SOA_FLOW_ID`.**
2. **Many predicates wrap columns in `TO_DATE(SUBSTR(...))`, `NVL(...)`, `LIKE`, or `OR`, which prevents normal index range scans.**
3. **At least one function (`srir_reverse_mapping_val`) uses row-by-row processing instead of a single set-based update.**
4. **The "latest BI row" logic repeatedly sorts and scans large BI data sets, instead of precomputing one row per business key once.**

If the timeout is happening inside a synchronous SOA invoke, the largest wins are:

- scope every statement by `SOA_FLOW_ID`
- stop converting date strings in every predicate
- replace row-by-row loops with one `UPDATE`/`MERGE`
- pre-stage the latest BI snapshot by key before updating the final table
- move purge/cleanup work out of the synchronous SOA path

## Highest-impact bottlenecks

### 1. Flow-unscoped validations cause full scans and wrong cross-flow behavior

Functions affected:

- `srir_check_mandatory_field`
- `srir_validate_timestamp`
- `srir_validate_quantity`
- `srir_validate_item`

Problem:

- these functions filter only on `status = 'NEW'`
- they do **not** restrict the source rows to `p_soa_flow_id`
- they insert errors using the input `p_soa_flow_id` even for rows belonging to other flows

Impact:

- full scan of all `NEW` rows in `stg_stock_recon_raw_tbl`
- error rows can be attributed to the wrong SOA flow
- downstream updates can mark unrelated rows as `ERROR_RAW`

Fix:

- add `r.soa_flow_id = p_soa_flow_id` to every source query and update
- use `SQL%ROWCOUNT` after the `INSERT` instead of `COUNT(*)` on the error table

### 2. Repeated string-to-date conversion disables index usage

Patterns repeated throughout the package:

```sql
TO_DATE(SUBSTR(snapshot_date_calc, 1, 10), 'DD/MM/YYYY')
TO_DATE(SUBSTR(snapshot_timestamp, 1, 10), 'DD/MM/YYYY')
TO_DATE(SUBSTR(snapshot_timestamp, 1, 10), 'YYYY-MM-DD')
```

Impact:

- Oracle must evaluate the expression row by row
- normal indexes on the base VARCHAR2 columns cannot be used for range predicates
- queries involving date ranges or equality become CPU-heavy and scan-heavy

Fix options:

1. **Best**: store real `DATE` or `TIMESTAMP` columns in staging tables
2. **Good**: add generated columns or function-based indexes on the exact expression used in predicates
3. **Minimum**: convert the incoming parameter once and avoid repeated conversions on both sides

### 3. `srir_reverse_mapping_val` is slow-by-slow

Problem:

- opens a cursor over RAW rows
- updates one row at a time inside a loop
- runs `EXISTS` and date conversion logic for each row

Impact:

- many context switches between SQL and PL/SQL
- repeated execution of the same predicates
- poor scaling when one flow contains many rows

Fix:

- replace the loop with one `UPDATE` statement scoped by `SOA_FLOW_ID`, organization, and optional date range

### 4. Latest BI row logic repeatedly sorts the BI table

Functions affected:

- `SRIR_update_matched_rows`
- `SRIR_insert_bi_only_rows`
- `SRIR_update_final_only_rows`

Problem:

- `ROW_NUMBER() OVER (...) ORDER BY SNAPSHOT_TIMESTAMP_ERP DESC` is recomputed inside a large join
- BI-only insert currently works from raw BI rows, not one latest row per business key
- `SRIR_update_final_only_rows` calculates `MAX(snapshot_timestamp_erp)` as a correlated scalar subquery for every updated row

Impact:

- large sorts on `STG_STOCK_RECON_BI_TBL`
- repeated scans of BI for the same flow
- possible duplicate work or duplicate inserts if BI has multiple rows for the same business key

Fix:

- precompute one BI row per business key using either:
  - a staging table populated once per `SOA_FLOW_ID`
  - a materialized view
  - a CTE using `KEEP (DENSE_RANK LAST ORDER BY snapshot_timestamp_erp)`

### 5. `NVL(...)`, `OR`, and comma-list matching reduce index access

Examples:

```sql
NVL(f.subinventory_locator,'~') = NVL(bi.subinventory_locator,'~')
(r.item_number_raw IS NOT NULL AND r.item_number_raw = w.item_key)
OR (r.item_number_raw IS NULL AND r.ean_raw = w.item_key)
INSTR(',' || REPLACE(m.famille_gestion_2_c, ' ', '') || ',', ...)
```

Impact:

- Oracle often cannot use a normal composite index efficiently
- join cardinality estimates become inaccurate
- plans become unstable as data volume grows

Fix:

- introduce normalized business-key columns:
  - `raw_item_key = NVL(item_number_raw, ean_raw)`
  - `subinventory_locator_key = NVL(subinventory_locator, '~')`
  - `stockable_item_number_key = NVL(stockable_item_number, '~')`
- if possible, normalize comma-separated family lists into one row per family value

### 6. Purge/orphan cleanup scans entire error tables

Functions affected:

- `SRIR_delete_old_snapshots`
- `SRIR_delete_old_snapshots_2`

Problem:

- deletes parent rows first, then runs `NOT EXISTS` orphan cleanup against the full error table
- `SRIR_delete_old_snapshots_2` does not initialize `v_snapshot_date`

Impact:

- large anti-join against the whole error table
- second function may delete nothing because comparisons use `NULL`

Fix:

- initialize `v_snapshot_date`
- delete child rows using the same flow/org/date predicate as the parent rows, before deleting the parent rows
- if orphan cleanup is still needed, index `str_id` and `stf_id`

### 7. Duplicate-file cleanup is O(n^2)-shaped

Function affected:

- `SRIR_CleanupDupFiles`

Problem:

- self-correlated `EXISTS` with `SUBSTR` and `LENGTH` on both sides

Impact:

- repeated string function evaluation
- poor scaling as file counts increase

Fix:

- use `ROW_NUMBER()` partitioned by a parsed file base name, then delete `rn > 1`

## Correctness defects that also affect performance

1. **`SRIR_delete_old_snapshots_2` never assigns `v_snapshot_date`.**
2. **Validation functions are not scoped to `SOA_FLOW_ID`.**
3. **`SRIR_update_eventId_calc` calls `SYS_GUID()` five times in the same expression.**

That last item is not the main timeout driver, but it is a correctness problem because pieces from different GUIDs are concatenated together.

## Recommended index strategy

The package would benefit from a small set of high-value indexes aligned to actual filters and joins.

### A. Raw table

If schema change is allowed, prefer generated columns:

```sql
-- Optional generated columns
-- snapshot_date_calc_dt    DATE         as parsed snapshot_date_calc
-- raw_item_key             VARCHAR2(...) as NVL(item_number_raw, ean_raw)

CREATE INDEX xsr_raw_i1
    ON stg_stock_recon_raw_tbl (soa_flow_id, status, organization_code_calc);

CREATE INDEX xsr_raw_i2
    ON stg_stock_recon_raw_tbl (
        soa_flow_id,
        status,
        organization_code_calc,
        TO_DATE(SUBSTR(snapshot_date_calc, 1, 10), 'DD/MM/YYYY')
    );

CREATE INDEX xsr_raw_i3
    ON stg_stock_recon_raw_tbl (
        soa_flow_id,
        status,
        NVL(item_number_raw, ean_raw)
    );

CREATE INDEX xsr_raw_i4
    ON stg_stock_recon_raw_tbl (str_id);
```

### B. Raw error table

```sql
CREATE INDEX xsr_raw_err_i1
    ON stg_stock_recon_raw_errors_tbl (soa_flow_id, error_code, str_id);

CREATE INDEX xsr_raw_err_i2
    ON stg_stock_recon_raw_errors_tbl (str_id);
```

### C. BI table

```sql
CREATE INDEX xsr_bi_i1
    ON stg_stock_recon_bi_tbl (
        soa_flow_id,
        organization_code,
        subinventory_name,
        NVL(subinventory_locator, '~'),
        NVL(stockable_item_number, '~'),
        snapshot_timestamp_erp
    );
```

If "latest BI row" is the dominant use case, a staging table or materialized view is better than adding more window sorts to live BI data.

### D. Final table

```sql
CREATE INDEX xsr_final_i1
    ON stg_stock_recon_final_tbl (
        soa_flow_id,
        status,
        organization_code,
        subinventory_name,
        NVL(subinventory_locator, '~'),
        NVL(stockable_item_number, '~')
    );

CREATE INDEX xsr_final_i2
    ON stg_stock_recon_final_tbl (stf_id);
```

### E. Work tables

```sql
CREATE INDEX xsr_work_i1
    ON stg_stock_recon_work_tbl (soa_flow_id, item_key);

CREATE INDEX xsr_work_items_i1
    ON stg_stock_recon_work_items (soa_flow_id, organization_code_calc, item_key);
```

## Query rewrite recommendations

### 1. Rewrite validation functions to use one flow only

Current pattern:

- scan all `NEW` rows
- insert errors
- scan the error table again with `COUNT(*)`

Better pattern:

- restrict the source to `p_soa_flow_id`
- capture `SQL%ROWCOUNT`
- update only rows from the same flow

### 2. Replace latest BI row window sort with grouped aggregation

Instead of:

```sql
ROW_NUMBER() OVER (
    PARTITION BY ...
    ORDER BY snapshot_timestamp_erp DESC
)
```

Prefer:

```sql
MAX(snapshot_timestamp_erp) KEEP (DENSE_RANK LAST ORDER BY snapshot_timestamp_erp)
MAX(quantity_erp)          KEEP (DENSE_RANK LAST ORDER BY snapshot_timestamp_erp)
```

This reduces the amount of row-by-row ranking done during the join and is easier to stage once per flow.

### 3. Replace row-by-row reverse mapping with one update

The package currently does:

- cursor over RAW rows
- one update per row

The rewrite should do:

- one set-based `UPDATE` with the optional start/end dates in the `WHERE` clause

### 4. Rewrite duplicate-file cleanup with analytics

Instead of self-joining RAW to RAW with parsed filename substrings, compute:

```sql
ROW_NUMBER() OVER (
    PARTITION BY soa_flow_id, file_base_name
    ORDER BY file_timestamp DESC
)
```

and delete `rn > 1`.

## SOA-specific recommendations

### 1. Do not keep purge and heavy reconciliation in the synchronous request path

The current package mixes:

- cleanup / purge
- validation
- master-data lookup
- BI comparison
- reverse mapping

If this entire chain executes inside one synchronous Database Adapter call, SOA waits for the slowest step.

Recommended pattern:

1. SOA writes one request row with `SOA_FLOW_ID`
2. SOA calls a lightweight procedure that marks the request as `QUEUED`
3. `DBMS_SCHEDULER` or another async worker processes the heavy package
4. SOA polls status or receives a callback/event

### 2. Keep each request small and flow-scoped

If possible, one invoke should process a narrow unit of work such as:

- one `SOA_FLOW_ID`
- one organization
- one snapshot date

Avoid "catch-all" scans over staging tables shared by many flows.

### 3. Pre-stage expensive join results

Best candidates for pre-staging:

- latest BI row per business key
- parsed or normalized date keys
- item match key (`NVL(item_number_raw, ean_raw)`)
- reverse mapping candidates

Doing this once per flow is much cheaper than repeating the same logic in multiple `MERGE` statements.

### 4. Avoid overusing `PARALLEL(8)` in SOA-triggered OLTP workloads

`PARALLEL(8)` can help in batch windows, but in synchronous SOA it can:

- increase wait time for PX servers
- consume resources needed by other transactions
- make latency less predictable

Recommendation:

- remove the hints from synchronous path first
- reintroduce parallelism only for proven batch jobs

### 5. Tune adapter fetch and payload behavior for large reads

For Database Adapter operations that fetch result sets:

- use a sensible JDBC fetch size / row prefetch
- avoid returning large XML payloads to SOA when the database can stage the result
- keep payload size thresholds realistic so the JVM does not spend time building oversized XML messages

### 6. Prefer procedures with status tables over long-running functions

For SOA integration, a status-table pattern is usually more robust than a long-running function that must finish before the adapter call returns.

## Alternative designs if timeout cannot be eliminated

### Option A: Materialized view for latest BI snapshot per key

Use when the BI latest-row lookup dominates runtime.

Materialized view key:

- `soa_flow_id`
- `organization_code`
- `subinventory_name`
- `subinventory_locator_key`
- `stockable_item_number_key`

Value columns:

- latest `snapshot_timestamp_erp`
- latest `quantity_erp`

Benefit:

- `SRIR_update_matched_rows` and `SRIR_insert_bi_only_rows` become simple joins

### Option B: Staging table populated once per flow

Populate a flow-scoped table with:

- parsed dates
- normalized item key
- latest BI row per key
- mapping lookup outcomes

Benefit:

- replaces repeated parsing, ranking, and matching logic with indexed joins to already-prepared data

### Option C: Async request / poll pattern

Use when SOA timeout is stricter than database processing time.

Pattern:

- SOA submits request row
- DB worker processes in background
- SOA polls `request_status` or receives callback

Benefit:

- eliminates synchronous adapter timeout as the limiting factor

### Option D: Table partitioning by snapshot date or load date

Use when purge and history volume are major costs.

Benefit:

- much faster purge of old snapshots
- smaller working set for current flows
- better local index maintenance

## Suggested implementation order

1. Fix the flow scoping bugs in all validation functions.
2. Replace `srir_reverse_mapping_val` loop with one `UPDATE`.
3. Precompute latest BI per business key and reuse it.
4. Add the raw/final/BI indexes aligned to `SOA_FLOW_ID`, status, org, and business keys.
5. Move purge and heavy reconciliation out of the synchronous SOA path if latency is still too high.

## Deliverables added in this branch

- `docs/stock-reconciliation-sql-performance-review.md`
- `sql/xx_stock_recon_int_rpt_pkg_hotspot_rewrites.sql`
