-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 05 Validate: the quality gate
-- MAGIC **Job task 5.** Runs the same proofs you ran by hand in Session 2, and saves every result in
-- MAGIC `ops.pipeline_check_results`.
-- MAGIC
-- MAGIC - **Row balance:** Bronze rows must equal Silver rows plus duplicates plus quarantined rows.
-- MAGIC - **KPI reconciliation:** Gold must match the approved totals. If the data window is not the approved one,
-- MAGIC   these lines say SKIPPED, because the approved totals describe a different period.
-- MAGIC
-- MAGIC If any line says CHECK and `fail_on_check` is true, this task **fails on purpose**, and the job stops.
-- MAGIC A pipeline that stops loudly is better than one that quietly delivers wrong numbers.

-- COMMAND ----------

-- Work inside our catalog, and read this run's batch id from the run settings.
USE CATALOG freshroots_catalog;

DECLARE OR REPLACE VARIABLE current_batch STRING;
SET VAR current_batch = (SELECT batch_id FROM ops.pipeline_config);

-- COMMAND ----------

-- Write the first line of this task's story in the run log.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'validate', 'STARTED', CAST(NULL AS STRING), current_timestamp();

-- COMMAND ----------

-- Clear this batch's earlier results, so the task is safe to run again.
DELETE FROM ops.pipeline_check_results WHERE batch_id = current_batch;

-- COMMAND ----------

-- Check 1: every table balances. Bronze rows = Silver rows + removed + quarantined.
INSERT INTO ops.pipeline_check_results
WITH bronze_rows AS (
  SELECT 'stores' AS table_name, count(*) AS n FROM bronze.stores
  UNION ALL SELECT 'customers', count(*) FROM bronze.customers
  UNION ALL SELECT 'products', count(*) FROM bronze.products
  UNION ALL SELECT 'orders', count(*) FROM bronze.orders
  UNION ALL SELECT 'order_items', count(*) FROM bronze.order_items
  UNION ALL SELECT 'payments', count(*) FROM bronze.payments
  UNION ALL SELECT 'returns', count(*) FROM bronze.`returns`
),
silver_rows AS (
  SELECT 'stores' AS table_name, count(*) AS n FROM silver.stores
  UNION ALL SELECT 'customers', count(*) FROM silver.customers
  UNION ALL SELECT 'products', count(*) FROM silver.products
  UNION ALL SELECT 'orders', count(*) FROM silver.orders
  UNION ALL SELECT 'order_items', count(*) FROM silver.order_items
  UNION ALL SELECT 'payments', count(*) FROM silver.payments
  UNION ALL SELECT 'returns', count(*) FROM silver.`returns`
),
exceptions AS (
  SELECT source_table AS table_name,
         count_if(action = 'REMOVED')     AS removed,
         count_if(action = 'QUARANTINED') AS quarantined
  FROM ops.data_exceptions
  GROUP BY source_table
)
SELECT current_batch, concat('balance:', b.table_name),
       CAST(b.n AS STRING),
       CAST(s.n + coalesce(e.removed, 0) + coalesce(e.quarantined, 0) AS STRING),
       IF(b.n = s.n + coalesce(e.removed, 0) + coalesce(e.quarantined, 0), 'PASS', 'CHECK'),
       current_timestamp()
FROM bronze_rows b
JOIN silver_rows s ON s.table_name = b.table_name
LEFT JOIN exceptions e ON e.table_name = b.table_name;

-- COMMAND ----------

-- Check 2: Gold must match the approved totals. SKIPPED when the window is not the approved one.
INSERT INTO ops.pipeline_check_results
WITH sales AS (
  SELECT f.*, d.year, st.country, op.channel
  FROM gold.vw_sales_lines f
  JOIN gold.dim_date d ON d.date_key = f.date_key
  JOIN gold.dim_store st ON st.store_key = f.store_key
  JOIN gold.dim_order_profile op ON op.order_profile_key = f.order_profile_key
),
g AS (
  SELECT count(DISTINCT order_id) AS orders, sum(quantity) AS units,
         sum(gross_amount) AS gross, sum(discount_amount) AS disc, sum(net_amount) AS net,
         count(DISTINCT CASE WHEN channel = 'Online' THEN order_id END) AS online_orders
  FROM sales
),
r AS (SELECT coalesce(sum(refund_amount), 0) AS refunds FROM gold.vw_refunds_approved),
gold_values AS (
  SELECT 'completed_orders' AS kpi_name, 'all' AS slice_type, 'all' AS slice_value,
         CAST(orders AS DECIMAL(20,6)) AS gold_value FROM g
  UNION ALL SELECT 'units_sold', 'all', 'all', CAST(units AS DECIMAL(20,6)) FROM g
  UNION ALL SELECT 'gross_sales', 'all', 'all', CAST(gross AS DECIMAL(20,6)) FROM g
  UNION ALL SELECT 'discounts', 'all', 'all', CAST(disc AS DECIMAL(20,6)) FROM g
  UNION ALL SELECT 'net_sales', 'all', 'all', CAST(net AS DECIMAL(20,6)) FROM g
  UNION ALL SELECT 'approved_refunds', 'all', 'all', CAST(refunds AS DECIMAL(20,6)) FROM r
  UNION ALL SELECT 'net_sales_after_returns', 'all', 'all',
    CAST(g.net - r.refunds AS DECIMAL(20,6)) FROM g, r
  UNION ALL SELECT 'average_order_value', 'all', 'all',
    CAST(round(g.net / g.orders, 4) AS DECIMAL(20,6)) FROM g
  UNION ALL SELECT 'return_rate', 'all', 'all',
    CAST(round(r.refunds / g.net, 6) AS DECIMAL(20,6)) FROM g, r
  UNION ALL SELECT 'online_share', 'all', 'all',
    CAST(round(g.online_orders / g.orders, 6) AS DECIMAL(20,6)) FROM g
  UNION ALL SELECT 'completed_orders', 'year', CAST(year AS STRING),
    CAST(count(DISTINCT order_id) AS DECIMAL(20,6)) FROM sales GROUP BY year
  UNION ALL SELECT 'net_sales', 'year', CAST(year AS STRING),
    CAST(sum(net_amount) AS DECIMAL(20,6)) FROM sales GROUP BY year
  UNION ALL SELECT 'completed_orders', 'country', country,
    CAST(count(DISTINCT order_id) AS DECIMAL(20,6)) FROM sales GROUP BY country
  UNION ALL SELECT 'net_sales', 'country', country,
    CAST(sum(net_amount) AS DECIMAL(20,6)) FROM sales GROUP BY country
),
approved_window AS (
  SELECT period_start = DATE '2023-01-01' AND period_end = DATE '2025-12-31' AS is_approved
  FROM ops.pipeline_config
)
SELECT
  current_batch,
  concat('kpi:', a.kpi_name, ':', a.slice_type, ':', a.slice_value),
  CAST(a.approved_value AS STRING),
  CAST(v.gold_value AS STRING),
  CASE WHEN NOT (SELECT is_approved FROM approved_window) THEN 'SKIPPED'
       WHEN abs(v.gold_value - a.approved_value) <= a.tolerance THEN 'PASS'
       ELSE 'CHECK' END,
  current_timestamp()
FROM ops.kpi_approved_totals a
LEFT JOIN gold_values v
  ON v.kpi_name = a.kpi_name AND v.slice_type = a.slice_type
 AND v.slice_value = a.slice_value;

-- COMMAND ----------

-- Count the results of this run.
SELECT result, count(*) AS checks
FROM ops.pipeline_check_results
WHERE batch_id = current_batch
GROUP BY result
ORDER BY result;

-- COMMAND ----------

-- Record that the checks finished. This line is written whether they passed or not.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'validate', 'CHECKS_DONE',
       concat('passed ', CAST(count_if(result = 'PASS') AS STRING),
              ', skipped ', CAST(count_if(result = 'SKIPPED') AS STRING),
              ', failed ', CAST(count_if(result = 'CHECK') AS STRING)),
       current_timestamp()
FROM ops.pipeline_check_results
WHERE batch_id = current_batch;

-- COMMAND ----------

-- THE QUALITY GATE. If any check says CHECK and fail_on_check is true, this task fails on purpose.
SELECT assert_true(
  f.failed = 0 OR c.fail_on_check = 'false',
  concat(CAST(f.failed AS STRING),
         ' quality check(s) failed. See ops.pipeline_check_results')) AS quality_gate
FROM (SELECT count_if(result = 'CHECK') AS failed
      FROM ops.pipeline_check_results WHERE batch_id = current_batch) f
CROSS JOIN ops.pipeline_config c;

-- COMMAND ----------

-- The gate passed. Tell the run log this task succeeded.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'validate', 'SUCCEEDED', 'quality gate passed', current_timestamp();
