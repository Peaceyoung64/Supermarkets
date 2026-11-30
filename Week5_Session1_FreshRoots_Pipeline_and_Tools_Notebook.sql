-- Databricks notebook source
-- MAGIC %md
-- MAGIC # FreshRoots Lakehouse
-- MAGIC ## Week 5, Session 1: Automate the pipeline, and build the agent's tools
-- MAGIC
-- MAGIC **The story.** It is 7:00 on Monday morning. The chief executive opens her report and the numbers are two
-- MAGIC weeks old. Nobody forgot on purpose: the pipeline only runs when a person clicks Run, and that person was on leave.
-- MAGIC Today we make the pipeline run by itself, tell us how it went, and stop loudly when something is wrong.
-- MAGIC Then we build the six tools that your Business Decision Agent will be allowed to use.
-- MAGIC
-- MAGIC **What you will do**
-- MAGIC - Add **parameters** (dials) so the pipeline can be rerun without editing code
-- MAGIC - Build a **Lakeflow Job** with five tasks that run in order
-- MAGIC - **Schedule** it, **monitor** it, and write the **runbook** so anyone can recover it
-- MAGIC - Build six **read-only SQL tools**, test them against the approved totals, and register them
-- MAGIC
-- MAGIC **How to use this notebook.** Run the cells in order with Shift + Enter. Parts 2 and 4 are done in the
-- MAGIC Databricks screens and in your own words, not in SQL.

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 0: Before we start
-- MAGIC This session uses five small **pipeline notebooks**, one for each task of the job. Import all of them
-- MAGIC into your workspace together with this notebook:
-- MAGIC
-- MAGIC `00_setup_once`, `01_configure_run`, `02_bronze`, `03_silver`, `04_gold`, `05_validate`
-- MAGIC
-- MAGIC Open `00_setup_once` and run it once from top to bottom. Then come back here.

-- COMMAND ----------

-- Step 0.1  Work inside our catalog.
USE CATALOG freshroots_catalog;

-- Step 0.2  Check the pipeline tables exist. You should see pipeline_config, pipeline_run_log,
-- pipeline_check_results, kpi_contract, kpi_approved_totals, value_map and data_exceptions.
SHOW TABLES IN ops;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 1: Parameters, the dials on the machine
-- MAGIC A **parameter** is a setting you can change without opening the code. Next January you will rerun this
-- MAGIC pipeline for a new date range. Without parameters you would edit dates in several places, and one would be
-- MAGIC missed. With parameters you turn one dial.
-- MAGIC
-- MAGIC We use three dials:
-- MAGIC
-- MAGIC | Dial | Why it is a dial |
-- MAGIC |---|---|
-- MAGIC | `period_start`, `period_end` | The data window is a business decision that changes |
-- MAGIC | `fail_on_check` | Sometimes you want a failed check to stop everything. Sometimes you only want a warning |
-- MAGIC
-- MAGIC **How it works.** The first task reads the dials and saves them in **one row** of `ops.pipeline_config`.
-- MAGIC Every later task reads that row. Because of that, all five tasks always agree, and the table doubles as a
-- MAGIC record of what settings each run used.
-- MAGIC
-- MAGIC Run `01_configure_run` yourself now, with the default settings, then look at what it saved.

-- COMMAND ----------

-- Step 1.1  The settings of the current run. Always exactly one row.
SELECT * FROM ops.pipeline_config;

-- COMMAND ----------

-- Step 1.2  See where the Silver rule reads the dial. Look at the CASE block in the orders rule:
-- the dates are no longer typed in. The rule asks the settings table instead.
SELECT period_start, period_end,
       datediff(period_end, period_start) + 1 AS days_in_window
FROM ops.pipeline_config;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 2: Build the job
-- MAGIC A **Lakeflow Job** runs notebooks (tasks) in an order you choose, on a schedule you choose, and keeps a record of every run.
-- MAGIC
-- MAGIC **Create the job**
-- MAGIC 1. In the left menu click **Jobs & Pipelines**, then **Create**, then **Job**. Name it `freshroots_pipeline`.
-- MAGIC 2. Add five **Notebook** tasks, one for each pipeline notebook. Choose **Serverless** compute.
-- MAGIC
-- MAGIC | Task name | Notebook | Depends on |
-- MAGIC |---|---|---|
-- MAGIC | configure | 01_configure_run | nothing |
-- MAGIC | bronze | 02_bronze | configure |
-- MAGIC | silver | 03_silver | bronze |
-- MAGIC | gold | 04_gold | silver |
-- MAGIC | validate | 05_validate | gold |
-- MAGIC
-- MAGIC 3. Add **Job parameters**. These fill the widgets in the notebooks:
-- MAGIC
-- MAGIC | Parameter | Value |
-- MAGIC |---|---|
-- MAGIC | `batch_id` | `{{job.run_id}}` |
-- MAGIC | `period_start` | `2023-01-01` |
-- MAGIC | `period_end` | `2025-12-31` |
-- MAGIC | `fail_on_check` | `true` |
-- MAGIC
-- MAGIC `{{job.run_id}}` is a **dynamic value**: Databricks replaces it with the real run number, so every run gets its own batch id.
-- MAGIC
-- MAGIC 4. Click **Run now**. The first full run takes several minutes, so teach the next part while it runs.
-- MAGIC
-- MAGIC **Free Edition limit.** At most five tasks can run at the same time. Our tasks run one after another, so we stay well inside it.

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 3: Schedule and monitor
-- MAGIC **Schedule.** In the job, open **Schedules and triggers**, add a **Scheduled** trigger, and choose a time such as every day at 6:00.
-- MAGIC The pipeline now runs while you sleep.
-- MAGIC
-- MAGIC **Monitor.** Open the **Runs** tab. Each run shows its tasks, their status and their duration. A red task tells you where to look.
-- MAGIC
-- MAGIC Our pipeline also writes its own story into tables, so you can ask questions about it with SQL.

-- COMMAND ----------

-- Step 3.1  The run log: when each task started and succeeded. Newest first.
-- A task with STARTED but no SUCCEEDED is a task that failed or is still running.
SELECT batch_id, task_name, event, detail, logged_at
FROM ops.pipeline_run_log
ORDER BY logged_at DESC
LIMIT 30;

-- COMMAND ----------

-- Step 3.2  How did the quality checks of the latest run go?
SELECT result, count(*) AS checks
FROM ops.pipeline_check_results
WHERE batch_id = (SELECT batch_id FROM ops.pipeline_config)
GROUP BY result
ORDER BY result;

-- COMMAND ----------

-- Step 3.3  Any check that says CHECK, with what we expected and what we got.
-- An empty result is good news.
SELECT check_name, expected, actual
FROM ops.pipeline_check_results
WHERE batch_id = (SELECT batch_id FROM ops.pipeline_config) AND result = 'CHECK';

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 4: The runbook
-- MAGIC A **runbook** is a short guide that lets anyone, on any day, run, check and recover the pipeline without calling you.
-- MAGIC Write yours in a document. Use this outline:
-- MAGIC
-- MAGIC | Section | What to write |
-- MAGIC |---|---|
-- MAGIC | Purpose | What the pipeline produces and who depends on it |
-- MAGIC | Schedule | When it runs and how long it normally takes |
-- MAGIC | Settings | The job parameters, their defaults and what each one does |
-- MAGIC | Healthy run | What success looks like: all five tasks green, check results all PASS |
-- MAGIC | If a task fails | Which table or screen to open first, and what each failure usually means |
-- MAGIC | How to recover | Fix the cause, then use **Repair run** to rerun only the failed task and those after it |
-- MAGIC | Who to tell | Who to contact and when |
-- MAGIC
-- MAGIC **Recover without starting again.** Every task is safe to rerun: Bronze and Silver rebuild their tables, and the exceptions are cleared before they are written.
-- MAGIC So after a failure you fix the cause and click **Repair run**. Databricks reruns only what failed, and what depends on it.

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 5: The agent's tools
-- MAGIC In Week 6 your Business Decision Agent will answer questions. It must not write its own SQL against raw tables.
-- MAGIC It may only call **approved tools**: SQL functions that you wrote, tested and registered.
-- MAGIC
-- MAGIC **Why SQL functions are a good form for a tool**
-- MAGIC - **Fixed inputs and fixed outputs.** The agent knows exactly what to send and what comes back.
-- MAGIC - **Read only by design.** A SQL function is one SELECT. It has no way to change data.
-- MAGIC - **The business rules are inherited.** Every tool reads the rule views from Gold, so a sale always means the same thing.
-- MAGIC - **Guardrails are in the function.** Unknown inputs return no rows, never a guess.
-- MAGIC - **Documented inputs.** Every function and every input has a comment, because the agent reads those comments to decide which tool to call and what to send.
-- MAGIC
-- MAGIC All inputs are required. To mean "all countries" or "all categories", pass `NULL`.

-- COMMAND ----------

-- Step 5.1  A schema just for tools, so permissions can be given to this one place.
CREATE SCHEMA IF NOT EXISTS freshroots_catalog.tools
COMMENT 'Approved read-only tools for the Business Decision Agent';

-- COMMAND ----------

-- TOOL 1: KPI summary. The ten contract KPIs for a date range and an optional country.
CREATE OR REPLACE FUNCTION freshroots_catalog.tools.kpi_summary(
  p_start DATE COMMENT 'First day, YYYY-MM-DD. Data starts 2023-01-01',
  p_end DATE COMMENT 'Last day, YYYY-MM-DD. Data ends 2025-12-31',
  p_country STRING COMMENT 'Exact country name, or NULL for all countries')
RETURNS TABLE (kpi_name STRING, kpi_value DECIMAL(20,6), calculation STRING)
COMMENT 'Headline KPIs for a period and optional country. Not for trends over time'
RETURN
WITH sales AS (
  SELECT f.order_id, f.quantity, f.gross_amount, f.discount_amount, f.net_amount,
         d.full_date, d.year_month, s.country, s.store_name, p.category, op.channel
  FROM freshroots_catalog.gold.vw_sales_lines f
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = f.date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = f.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = f.product_key
  JOIN freshroots_catalog.gold.dim_order_profile op
    ON op.order_profile_key = f.order_profile_key
  WHERE d.full_date BETWEEN p_start AND p_end
    AND (p_country IS NULL OR s.country = p_country)
),
refunds AS (
  SELECT coalesce(sum(refund_amount), 0) AS amount
  FROM (
    SELECT r.return_id, r.refund_amount, d.full_date, s.country, s.store_name, p.category
    FROM freshroots_catalog.gold.vw_refunds_approved r
    JOIN freshroots_catalog.gold.dim_date d ON d.date_key = r.return_date_key
    JOIN freshroots_catalog.gold.dim_store s ON s.store_key = r.store_key
    JOIN freshroots_catalog.gold.dim_product p ON p.product_key = r.product_key
    WHERE d.full_date BETWEEN p_start AND p_end
      AND (p_country IS NULL OR s.country = p_country)
  )
),
g AS (
  SELECT count(DISTINCT order_id) AS orders,
         coalesce(sum(quantity), 0) AS units,
         coalesce(sum(gross_amount), 0) AS gross,
         coalesce(sum(discount_amount), 0) AS disc,
         coalesce(sum(net_amount), 0) AS net,
         count(DISTINCT CASE WHEN channel = 'Online' THEN order_id END) AS online_orders
  FROM sales
)
SELECT 'completed_orders' AS kpi_name, CAST(orders AS DECIMAL(20,6)) AS kpi_value,
       'count distinct order_id' AS calculation FROM g
UNION ALL SELECT 'units_sold', CAST(units AS DECIMAL(20,6)), 'sum of quantity' FROM g
UNION ALL SELECT 'gross_sales', CAST(gross AS DECIMAL(20,6)), 'sum of gross_amount' FROM g
UNION ALL SELECT 'discounts', CAST(disc AS DECIMAL(20,6)), 'sum of discount_amount' FROM g
UNION ALL SELECT 'net_sales', CAST(net AS DECIMAL(20,6)), 'sum of net_amount' FROM g
UNION ALL SELECT 'approved_refunds', CAST(amount AS DECIMAL(20,6)),
       'sum of refund_amount' FROM refunds
UNION ALL SELECT 'net_sales_after_returns', CAST(g.net - rf.amount AS DECIMAL(20,6)),
       'net_sales minus approved_refunds' FROM g, refunds rf
UNION ALL SELECT 'average_order_value',
       CAST(round(g.net / nullif(g.orders, 0), 4) AS DECIMAL(20,6)),
       'net_sales / completed_orders' FROM g
UNION ALL SELECT 'return_rate',
       CAST(round(rf.amount / nullif(g.net, 0), 6) AS DECIMAL(20,6)),
       'approved_refunds / net_sales' FROM g, refunds rf
UNION ALL SELECT 'online_share',
       CAST(round(g.online_orders / nullif(g.orders, 0), 6) AS DECIMAL(20,6)),
       'online orders / completed orders' FROM g;

-- COMMAND ----------

-- TOOL 2: Sales trend. One row per month, with an optional country and category.
CREATE OR REPLACE FUNCTION freshroots_catalog.tools.sales_trend(
  p_start DATE COMMENT 'First day, YYYY-MM-DD. Data starts 2023-01-01',
  p_end DATE COMMENT 'Last day, YYYY-MM-DD. Data ends 2025-12-31',
  p_country STRING COMMENT 'Exact country name, or NULL for all countries',
  p_category STRING COMMENT 'Exact category name, or NULL for all categories')
RETURNS TABLE (year_month STRING, net_sales DECIMAL(20,2), gross_sales DECIMAL(20,2),
               discounts DECIMAL(20,2), discount_rate DECIMAL(12,6),
               completed_orders BIGINT, units_sold BIGINT)
COMMENT 'Monthly net sales and discount rate. Use for trends over time'
RETURN
WITH sales AS (
  SELECT f.order_id, f.quantity, f.gross_amount, f.discount_amount, f.net_amount,
         d.full_date, d.year_month, s.country, s.store_name, p.category, op.channel
  FROM freshroots_catalog.gold.vw_sales_lines f
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = f.date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = f.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = f.product_key
  JOIN freshroots_catalog.gold.dim_order_profile op
    ON op.order_profile_key = f.order_profile_key
  WHERE d.full_date BETWEEN p_start AND p_end
    AND (p_country IS NULL OR s.country = p_country)
    AND (p_category IS NULL OR p.category = p_category)
)
SELECT year_month,
       CAST(sum(net_amount) AS DECIMAL(20,2)) AS net_sales,
       CAST(sum(gross_amount) AS DECIMAL(20,2)) AS gross_sales,
       CAST(sum(discount_amount) AS DECIMAL(20,2)) AS discounts,
       CAST(round(sum(discount_amount) / nullif(sum(gross_amount), 0), 6)
            AS DECIMAL(12,6)) AS discount_rate,
       count(DISTINCT order_id) AS completed_orders,
       CAST(sum(quantity) AS BIGINT) AS units_sold
FROM sales
GROUP BY year_month
ORDER BY year_month;

-- COMMAND ----------

-- TOOL 3: Period variance. Net sales now versus a base period, by group.
CREATE OR REPLACE FUNCTION freshroots_catalog.tools.period_variance(
  p_start DATE COMMENT 'First day of the current period, YYYY-MM-DD',
  p_end DATE COMMENT 'Last day of the current period, YYYY-MM-DD',
  p_base_start DATE COMMENT 'First day of the comparison period, YYYY-MM-DD',
  p_base_end DATE COMMENT 'Last day of the comparison period, YYYY-MM-DD',
  p_dimension STRING COMMENT 'Group by: country, category or store (lowercase)')
RETURNS TABLE (dimension_value STRING, current_net_sales DECIMAL(20,2),
               base_net_sales DECIMAL(20,2), variance_amount DECIMAL(20,2),
               variance_pct DECIMAL(12,2))
COMMENT 'Net sales now versus a base period. Use for what changed, and where'
RETURN
WITH lines AS (
  SELECT
    CASE p_dimension
      WHEN 'country' THEN s.country
      WHEN 'category' THEN p.category
      WHEN 'store' THEN s.store_name
    END AS dimension_value,
    d.full_date, f.net_amount
  FROM freshroots_catalog.gold.vw_sales_lines f
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = f.date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = f.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = f.product_key
  WHERE d.full_date BETWEEN p_start AND p_end
     OR d.full_date BETWEEN p_base_start AND p_base_end
),
agg AS (
  SELECT dimension_value,
    sum(CASE WHEN full_date BETWEEN p_start AND p_end THEN net_amount ELSE 0 END) AS cur,
    sum(CASE WHEN full_date BETWEEN p_base_start AND p_base_end
             THEN net_amount ELSE 0 END) AS base_amt
  FROM lines
  WHERE dimension_value IS NOT NULL
  GROUP BY dimension_value
)
SELECT dimension_value,
       CAST(cur AS DECIMAL(20,2)) AS current_net_sales,
       CAST(base_amt AS DECIMAL(20,2)) AS base_net_sales,
       CAST(cur - base_amt AS DECIMAL(20,2)) AS variance_amount,
       CAST(round(100.0 * (cur - base_amt) / nullif(base_amt, 0), 2)
            AS DECIMAL(12,2)) AS variance_pct
FROM agg
ORDER BY cur - base_amt;

-- COMMAND ----------

-- TOOL 4: Return risk. Refunds as a share of sales, against the overall rate.
CREATE OR REPLACE FUNCTION freshroots_catalog.tools.return_risk(
  p_start DATE COMMENT 'First day, YYYY-MM-DD. Data starts 2023-01-01',
  p_end DATE COMMENT 'Last day, YYYY-MM-DD. Data ends 2025-12-31',
  p_dimension STRING COMMENT 'Group by: country, category or store (lowercase)',
  p_country STRING COMMENT 'Exact country name, or NULL for all countries')
RETURNS TABLE (dimension_value STRING, net_sales DECIMAL(20,2),
               approved_refunds DECIMAL(20,2), approved_returns BIGINT,
               return_rate DECIMAL(12,6), risk_index DECIMAL(12,4))
COMMENT 'Return rate by group. Use for return problems. risk_index 1.0 is average'
RETURN
WITH sold AS (
  SELECT
    CASE p_dimension
      WHEN 'country' THEN s.country
      WHEN 'category' THEN p.category
      WHEN 'store' THEN s.store_name
    END AS dimension_value,
    sum(f.net_amount) AS net
  FROM freshroots_catalog.gold.vw_sales_lines f
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = f.date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = f.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = f.product_key
  WHERE d.full_date BETWEEN p_start AND p_end
    AND (p_country IS NULL OR s.country = p_country)
  GROUP BY 1
),
refunded AS (
  SELECT
    CASE p_dimension
      WHEN 'country' THEN s.country
      WHEN 'category' THEN p.category
      WHEN 'store' THEN s.store_name
    END AS dimension_value,
    sum(r.refund_amount) AS refunds, count(*) AS n
  FROM freshroots_catalog.gold.vw_refunds_approved r
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = r.return_date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = r.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = r.product_key
  WHERE d.full_date BETWEEN p_start AND p_end
    AND (p_country IS NULL OR s.country = p_country)
  GROUP BY 1
),
joined AS (
  SELECT coalesce(sold.dimension_value, refunded.dimension_value) AS dimension_value,
         coalesce(sold.net, 0) AS net, coalesce(refunded.refunds, 0) AS refunds,
         coalesce(refunded.n, 0) AS n
  FROM sold FULL OUTER JOIN refunded ON sold.dimension_value = refunded.dimension_value
  WHERE coalesce(sold.dimension_value, refunded.dimension_value) IS NOT NULL
),
overall AS (SELECT sum(refunds) / nullif(sum(net), 0) AS overall_rate FROM joined)
SELECT dimension_value,
       CAST(net AS DECIMAL(20,2)) AS net_sales,
       CAST(refunds AS DECIMAL(20,2)) AS approved_refunds,
       CAST(n AS BIGINT) AS approved_returns,
       CAST(round(refunds / nullif(net, 0), 6) AS DECIMAL(12,6)) AS return_rate,
       CAST(round((refunds / nullif(net, 0)) / nullif(overall_rate, 0), 4)
            AS DECIMAL(12,4)) AS risk_index
FROM joined CROSS JOIN overall
ORDER BY risk_index DESC;

-- COMMAND ----------

-- TOOL 5: Compare two groups side by side, for example two countries or two stores.
CREATE OR REPLACE FUNCTION freshroots_catalog.tools.compare_groups(
  p_start DATE COMMENT 'First day, YYYY-MM-DD. Data starts 2023-01-01',
  p_end DATE COMMENT 'Last day, YYYY-MM-DD. Data ends 2025-12-31',
  p_dimension STRING COMMENT 'Group by: country, category or store (lowercase)',
  p_group_a STRING COMMENT 'Exact name of the first group to compare',
  p_group_b STRING COMMENT 'Exact name of the second group to compare')
RETURNS TABLE (metric STRING, group_a_value DECIMAL(20,6), group_b_value DECIMAL(20,6),
               difference DECIMAL(20,6))
COMMENT 'Two groups side by side. difference is group A minus group B'
RETURN
WITH s AS (
  SELECT
    CASE p_dimension
      WHEN 'country' THEN s.country
      WHEN 'category' THEN p.category
      WHEN 'store' THEN s.store_name
    END AS grp,
    f.order_id, f.gross_amount, f.discount_amount, f.net_amount
  FROM freshroots_catalog.gold.vw_sales_lines f
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = f.date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = f.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = f.product_key
  WHERE d.full_date BETWEEN p_start AND p_end
),
sa AS (
  SELECT grp, count(DISTINCT order_id) AS orders, sum(net_amount) AS net,
         sum(gross_amount) AS gross, sum(discount_amount) AS disc
  FROM s
  WHERE grp IN (p_group_a, p_group_b)
  GROUP BY grp
),
ra AS (
  SELECT
    CASE p_dimension
      WHEN 'country' THEN s.country
      WHEN 'category' THEN p.category
      WHEN 'store' THEN s.store_name
    END AS grp,
    sum(r.refund_amount) AS refunds
  FROM freshroots_catalog.gold.vw_refunds_approved r
  JOIN freshroots_catalog.gold.dim_date d ON d.date_key = r.return_date_key
  JOIN freshroots_catalog.gold.dim_store s ON s.store_key = r.store_key
  JOIN freshroots_catalog.gold.dim_product p ON p.product_key = r.product_key
  WHERE d.full_date BETWEEN p_start AND p_end
  GROUP BY 1
),
m AS (
  SELECT sa.grp, sa.net, sa.orders, sa.net / nullif(sa.orders, 0) AS aov,
         sa.disc / nullif(sa.gross, 0) AS discount_rate,
         coalesce(ra.refunds, 0) AS refunds,
         coalesce(ra.refunds, 0) / nullif(sa.net, 0) AS return_rate
  FROM sa LEFT JOIN ra ON ra.grp = sa.grp
),
pivoted AS (
  SELECT 'net_sales' AS metric,
         max(CASE WHEN grp = p_group_a THEN net END) AS a,
         max(CASE WHEN grp = p_group_b THEN net END) AS b FROM m
  UNION ALL SELECT 'completed_orders',
         max(CASE WHEN grp = p_group_a THEN orders END),
         max(CASE WHEN grp = p_group_b THEN orders END) FROM m
  UNION ALL SELECT 'average_order_value',
         max(CASE WHEN grp = p_group_a THEN aov END),
         max(CASE WHEN grp = p_group_b THEN aov END) FROM m
  UNION ALL SELECT 'discount_rate',
         max(CASE WHEN grp = p_group_a THEN discount_rate END),
         max(CASE WHEN grp = p_group_b THEN discount_rate END) FROM m
  UNION ALL SELECT 'approved_refunds',
         max(CASE WHEN grp = p_group_a THEN refunds END),
         max(CASE WHEN grp = p_group_b THEN refunds END) FROM m
  UNION ALL SELECT 'return_rate',
         max(CASE WHEN grp = p_group_a THEN return_rate END),
         max(CASE WHEN grp = p_group_b THEN return_rate END) FROM m
)
SELECT metric, CAST(a AS DECIMAL(20,6)) AS group_a_value,
       CAST(b AS DECIMAL(20,6)) AS group_b_value,
       CAST(a - b AS DECIMAL(20,6)) AS difference
FROM pivoted;

-- COMMAND ----------

-- TOOL 6: Data health. Is every table balanced? Call this before trusting a number.
CREATE OR REPLACE FUNCTION freshroots_catalog.tools.data_health()
RETURNS TABLE (source_table STRING, bronze_rows BIGINT, silver_rows BIGINT,
               removed BIGINT, quarantined BIGINT, flagged BIGINT, status STRING)
COMMENT 'Call this first. BALANCED is healthy for a table, CHECK is not'
RETURN
WITH bronze AS (
  SELECT 'stores' AS t, count(*) AS n FROM freshroots_catalog.bronze.stores
  UNION ALL SELECT 'customers', count(*) FROM freshroots_catalog.bronze.customers
  UNION ALL SELECT 'products', count(*) FROM freshroots_catalog.bronze.products
  UNION ALL SELECT 'orders', count(*) FROM freshroots_catalog.bronze.orders
  UNION ALL SELECT 'order_items', count(*) FROM freshroots_catalog.bronze.order_items
  UNION ALL SELECT 'payments', count(*) FROM freshroots_catalog.bronze.payments
  UNION ALL SELECT 'returns', count(*) FROM freshroots_catalog.bronze.`returns`
),
silver AS (
  SELECT 'stores' AS t, count(*) AS n FROM freshroots_catalog.silver.stores
  UNION ALL SELECT 'customers', count(*) FROM freshroots_catalog.silver.customers
  UNION ALL SELECT 'products', count(*) FROM freshroots_catalog.silver.products
  UNION ALL SELECT 'orders', count(*) FROM freshroots_catalog.silver.orders
  UNION ALL SELECT 'order_items', count(*) FROM freshroots_catalog.silver.order_items
  UNION ALL SELECT 'payments', count(*) FROM freshroots_catalog.silver.payments
  UNION ALL SELECT 'returns', count(*) FROM freshroots_catalog.silver.`returns`
),
ex AS (
  SELECT source_table AS t,
         count_if(action = 'REMOVED') AS removed,
         count_if(action = 'QUARANTINED') AS quarantined,
         count_if(action = 'FLAGGED') AS flagged
  FROM freshroots_catalog.ops.data_exceptions
  GROUP BY source_table
)
SELECT b.t AS source_table, b.n AS bronze_rows, s.n AS silver_rows,
       coalesce(e.removed, 0) AS removed, coalesce(e.quarantined, 0) AS quarantined,
       coalesce(e.flagged, 0) AS flagged,
       IF(b.n = s.n + coalesce(e.removed, 0) + coalesce(e.quarantined, 0),
          'BALANCED', 'CHECK') AS status
FROM bronze b
JOIN silver s ON s.t = b.t
LEFT JOIN ex e ON e.t = b.t
ORDER BY b.t;

-- COMMAND ----------

-- Step 5.8  The tool registry: the approved list. Not listed means not allowed.
CREATE OR REPLACE TABLE freshroots_catalog.tools.tool_registry
COMMENT 'The approved tools, their inputs, outputs and guardrails'
AS
SELECT * FROM VALUES
  ('kpi_summary',
   'The ten contract KPIs for a date range and an optional country',
   'p_start DATE, p_end DATE, p_country STRING (NULL means all)',
   'kpi_name, kpi_value, calculation',
   'Read only. Uses the rule views. An empty range gives zeros',
   'SELECT * FROM tools.kpi_summary(
DATE ''2025-01-01'', DATE ''2025-12-31'', NULL)'),
  ('sales_trend',
   'Monthly sales trend with an optional country and category',
   'p_start, p_end DATE, p_country, p_category STRING (NULL means all)',
   'year_month, net_sales, gross_sales, discounts, discount_rate, completed_orders, units_sold',
   'Read only. Start after end returns no rows',
   'SELECT * FROM tools.sales_trend(
DATE ''2025-01-01'', DATE ''2025-12-31'', NULL, NULL)'),
  ('period_variance',
   'Net sales now versus a base period, by country, category or store',
   'p_start, p_end, p_base_start, p_base_end DATE, p_dimension STRING',
   'dimension_value, current_net_sales, base_net_sales, variance_amount, variance_pct',
   'Read only. Unknown dimension returns no rows',
   'SELECT * FROM tools.period_variance(
DATE ''2025-01-01'', DATE ''2025-12-31'',
DATE ''2024-01-01'', DATE ''2024-12-31'', ''country'')'),
  ('return_risk',
   'Refunds as a share of sales, compared with the overall rate',
   'p_start DATE, p_end DATE, p_dimension STRING, p_country STRING (NULL means all)',
   'dimension_value, net_sales, approved_refunds, approved_returns, return_rate, risk_index',
   'Read only. Unknown dimension returns no rows',
   'SELECT * FROM tools.return_risk(
DATE ''2025-01-01'', DATE ''2025-12-31'', ''category'', NULL)'),
  ('compare_groups',
   'Two countries, categories or stores side by side',
   'p_start DATE, p_end DATE, p_dimension STRING, p_group_a STRING, p_group_b STRING',
   'metric, group_a_value, group_b_value, difference',
   'Read only. Unknown groups return empty values',
   'SELECT * FROM tools.compare_groups(
DATE ''2025-01-01'', DATE ''2025-12-31'',
''country'', ''Panama'', ''Ecuador'')'),
  ('data_health',
   'Row balance and exception counts for every table',
   'none',
   'source_table, bronze_rows, silver_rows, removed, quarantined, flagged, status',
   'Read only. The agent calls this first, before it trusts any number',
   'SELECT * FROM tools.data_health()')
AS t(tool_name, purpose, inputs, output_columns, guardrails, example_call);

-- COMMAND ----------

-- Step 5.9  Read the registry.
SELECT tool_name, purpose, inputs FROM freshroots_catalog.tools.tool_registry;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC ## Try every tool once
-- MAGIC Each call below uses real inputs. Read the result before you move on. Ask yourself: could an agent use this output to answer a manager?

-- COMMAND ----------

-- Step 5.10  KPI summary for 2025, all countries.
SELECT * FROM freshroots_catalog.tools.kpi_summary(
  DATE '2025-01-01', DATE '2025-12-31', NULL);

-- COMMAND ----------

-- Step 5.11  Monthly trend for Panama in 2025, all categories.
SELECT * FROM freshroots_catalog.tools.sales_trend(
  DATE '2025-01-01', DATE '2025-12-31', 'Panama', NULL);

-- COMMAND ----------

-- Step 5.12  Net sales by country: 2025 compared with 2024.
SELECT * FROM freshroots_catalog.tools.period_variance(
  DATE '2025-01-01', DATE '2025-12-31', DATE '2024-01-01', DATE '2024-12-31', 'country');

-- COMMAND ----------

-- Step 5.13  Return risk by category in 2025, all countries.
SELECT * FROM freshroots_catalog.tools.return_risk(
  DATE '2025-01-01', DATE '2025-12-31', 'category', NULL);

-- COMMAND ----------

-- Step 5.14  Panama against Ecuador in 2025.
SELECT * FROM freshroots_catalog.tools.compare_groups(
  DATE '2025-01-01', DATE '2025-12-31', 'country', 'Panama', 'Ecuador');

-- COMMAND ----------

-- Step 5.15  The data health tool. Every status should say BALANCED.
SELECT * FROM freshroots_catalog.tools.data_health();

-- COMMAND ----------

-- MAGIC %md
-- MAGIC ## Test the tools before anyone relies on them
-- MAGIC A tool the agent can call is a tool the business will trust. So we test each one against numbers we already trust: the **approved totals** from Session 2.
-- MAGIC Every line must say PASS. The last three tests check the **guardrails**: bad inputs must return nothing, not a guess.

-- COMMAND ----------

-- Step 5.16  TOOL TESTS. Every line should say PASS.
WITH tests AS (
  SELECT concat('kpi_summary: ', a.kpi_name) AS test_name,
         CAST(a.approved_value AS STRING) AS expected, CAST(k.kpi_value AS STRING) AS actual,
         IF(abs(k.kpi_value - a.approved_value) <= a.tolerance, 'PASS', 'CHECK') AS result
  FROM ops.kpi_approved_totals a
  JOIN freshroots_catalog.tools.kpi_summary(
         DATE '2023-01-01', DATE '2025-12-31', CAST(NULL AS STRING)) k
    ON k.kpi_name = a.kpi_name
  WHERE a.slice_type = 'all'
  UNION ALL
  SELECT 'kpi_summary: Panama net sales', CAST(a.approved_value AS STRING),
         CAST(k.kpi_value AS STRING),
         IF(abs(k.kpi_value - a.approved_value) <= a.tolerance, 'PASS', 'CHECK')
  FROM ops.kpi_approved_totals a
  JOIN freshroots_catalog.tools.kpi_summary(
         DATE '2023-01-01', DATE '2025-12-31', 'Panama') k ON k.kpi_name = 'net_sales'
  WHERE a.kpi_name = 'net_sales' AND a.slice_type = 'country' AND a.slice_value = 'Panama'
  UNION ALL
  SELECT 'sales_trend: months add up to net sales', CAST(a.approved_value AS STRING),
         CAST(sum(t.net_sales) AS STRING),
         IF(abs(sum(t.net_sales) - a.approved_value) <= a.tolerance AND count(*) = 36,
            'PASS', 'CHECK')
  FROM ops.kpi_approved_totals a
  CROSS JOIN freshroots_catalog.tools.sales_trend(
         DATE '2023-01-01', DATE '2025-12-31', CAST(NULL AS STRING), CAST(NULL AS STRING)) t
  WHERE a.kpi_name = 'net_sales' AND a.slice_type = 'all'
  GROUP BY a.approved_value, a.tolerance
  UNION ALL
  SELECT 'period_variance: 2025 sales add up', CAST(a.approved_value AS STRING),
         CAST(sum(v.current_net_sales) AS STRING),
         IF(abs(sum(v.current_net_sales) - a.approved_value) <= a.tolerance, 'PASS', 'CHECK')
  FROM ops.kpi_approved_totals a
  CROSS JOIN freshroots_catalog.tools.period_variance(
         DATE '2025-01-01', DATE '2025-12-31', DATE '2024-01-01', DATE '2024-12-31',
         'country') v
  WHERE a.kpi_name = 'net_sales' AND a.slice_type = 'year' AND a.slice_value = '2025'
  GROUP BY a.approved_value, a.tolerance
  UNION ALL
  SELECT 'return_risk: refunds add up', CAST(a.approved_value AS STRING),
         CAST(sum(r.approved_refunds) AS STRING),
         IF(abs(sum(r.approved_refunds) - a.approved_value) <= a.tolerance, 'PASS', 'CHECK')
  FROM ops.kpi_approved_totals a
  CROSS JOIN freshroots_catalog.tools.return_risk(
         DATE '2023-01-01', DATE '2025-12-31', 'country', CAST(NULL AS STRING)) r
  WHERE a.kpi_name = 'approved_refunds' AND a.slice_type = 'all'
  GROUP BY a.approved_value, a.tolerance
  UNION ALL
  SELECT 'compare_groups: Panama net sales', CAST(a.approved_value AS STRING),
         CAST(c.group_a_value AS STRING),
         IF(abs(c.group_a_value - a.approved_value) <= a.tolerance, 'PASS', 'CHECK')
  FROM ops.kpi_approved_totals a
  JOIN freshroots_catalog.tools.compare_groups(
         DATE '2023-01-01', DATE '2025-12-31', 'country', 'Panama', 'Ecuador') c
    ON c.metric = 'net_sales'
  WHERE a.kpi_name = 'net_sales' AND a.slice_type = 'country' AND a.slice_value = 'Panama'
  UNION ALL
  SELECT 'data_health: every table balanced', '7', CAST(count_if(status = 'BALANCED') AS STRING),
         IF(count_if(status = 'BALANCED') = 7, 'PASS', 'CHECK')
  FROM freshroots_catalog.tools.data_health()
  UNION ALL
  SELECT 'guardrail: unknown dimension returns no rows', '0', CAST(count(*) AS STRING),
         IF(count(*) = 0, 'PASS', 'CHECK')
  FROM freshroots_catalog.tools.period_variance(
         DATE '2025-01-01', DATE '2025-12-31', DATE '2024-01-01', DATE '2024-12-31', 'weather')
  UNION ALL
  SELECT 'guardrail: start after end returns no rows', '0', CAST(count(*) AS STRING),
         IF(count(*) = 0, 'PASS', 'CHECK')
  FROM freshroots_catalog.tools.sales_trend(
         DATE '2025-12-31', DATE '2025-01-01', CAST(NULL AS STRING), CAST(NULL AS STRING))
  UNION ALL
  SELECT 'guardrail: unknown return risk dimension', '0', CAST(count(*) AS STRING),
         IF(count(*) = 0, 'PASS', 'CHECK')
  FROM freshroots_catalog.tools.return_risk(
         DATE '2025-01-01', DATE '2025-12-31', 'weather', CAST(NULL AS STRING))
)
SELECT test_name, expected, actual, result FROM tests ORDER BY test_name;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC ## Read only, and who may call what
-- MAGIC These tools are read only for two reasons. A SQL function is one SELECT, so it cannot change data. And in a real workspace you also control **who may call it**.
-- MAGIC Give the agent's identity access to the tools and the Gold layer, and nothing else. These are the statements a real workspace would use. They are shown for learning,
-- MAGIC because Free Edition has a single user, so you cannot test them here.
-- MAGIC
-- MAGIC ```sql
-- MAGIC -- NOT RUN in class. The agent's identity is a service principal or group, here called `agent_service`.
-- MAGIC GRANT USE CATALOG ON CATALOG freshroots_catalog TO `agent_service`;
-- MAGIC GRANT USE SCHEMA ON SCHEMA freshroots_catalog.tools TO `agent_service`;
-- MAGIC GRANT EXECUTE ON SCHEMA freshroots_catalog.tools TO `agent_service`;
-- MAGIC GRANT USE SCHEMA, SELECT ON SCHEMA freshroots_catalog.gold TO `agent_service`;
-- MAGIC ```
-- MAGIC
-- MAGIC Notice what is missing: no access to Bronze, no access to Silver, and no permission to write anywhere.
-- MAGIC
-- MAGIC # Wrap-up
-- MAGIC **Checklist before you leave**
-- MAGIC - The job has five tasks in the right order, with job parameters, and one full run succeeded
-- MAGIC - The job has a schedule
-- MAGIC - The run log and check results tell the story of the run
-- MAGIC - Your runbook outline is written
-- MAGIC - Six tools exist, all test lines say PASS, and the registry lists them
-- MAGIC
-- MAGIC **Next session:** you meet the agent pattern, and build the first version of your Business Decision Agent on top of these tools.
