-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 00 Setup once: the pieces every pipeline run needs
-- MAGIC Run this notebook **once** before the first job run. It is safe to run again.
-- MAGIC
-- MAGIC It creates: the cleaning functions and the mapping table from Session 2, the exceptions table, and four new
-- MAGIC tables that make the pipeline observable: the **run settings**, the **run log**, the **check results**, and
-- MAGIC the **approved KPI totals**.

-- COMMAND ----------

-- Work inside our catalog.
USE CATALOG freshroots_catalog;

-- COMMAND ----------

-- Step 1.1  Four reusable cleaning functions. Each returns NULL if it cannot read a value.

CREATE OR REPLACE FUNCTION ops.clean_money(s STRING)
RETURNS DECIMAL(12,2)
COMMENT 'Turns text like $1,234.56 into a number'
RETURN try_cast(regexp_replace(trim(s), '[$,]', '') AS DECIMAL(12,2));

CREATE OR REPLACE FUNCTION ops.clean_int(s STRING)
RETURNS INT
COMMENT 'Turns text like 2 or 2.0 into a whole number'
RETURN CAST(try_cast(trim(s) AS DECIMAL(12,2)) AS INT);

CREATE OR REPLACE FUNCTION ops.clean_date(s STRING)
RETURNS DATE
COMMENT 'Reads 2024-03-05, 05/03/2024 or March 05, 2024 as a date'
RETURN CASE
  WHEN trim(s) RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
    THEN CAST(try_to_timestamp(trim(s), 'yyyy-MM-dd') AS DATE)
  WHEN trim(s) RLIKE '^[0-9]{2}/[0-9]{2}/[0-9]{4}$'
    THEN CAST(try_to_timestamp(trim(s), 'dd/MM/yyyy') AS DATE)
  WHEN trim(s) RLIKE '^[A-Za-z]+ [0-9]{2}, [0-9]{4}$'
    THEN CAST(try_to_timestamp(trim(s), 'MMMM dd, yyyy') AS DATE)
END;

CREATE OR REPLACE FUNCTION ops.clean_timestamp(s STRING)
RETURNS TIMESTAMP
COMMENT 'Reads three timestamp layouts. Slashes always mean day first'
RETURN CASE
  WHEN trim(s) RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
    THEN try_to_timestamp(trim(s), 'yyyy-MM-dd HH:mm:ss')
  WHEN trim(s) RLIKE '^[0-9]{2}/[0-9]{2}/[0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
    THEN try_to_timestamp(trim(s), 'dd/MM/yyyy HH:mm:ss')
  WHEN trim(s) RLIKE '^[0-9]{2}-[A-Za-z]{3}-[0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
    THEN try_to_timestamp(trim(s), 'dd-MMM-yyyy HH:mm:ss')
END;

-- COMMAND ----------

-- Step 1.3  Mapping table: every spelling we have seen, and the value it becomes.
-- raw_value is always lower case and trimmed, so one rule catches 'USA', 'usa ' and 'Usa'.
CREATE OR REPLACE TABLE ops.value_map
COMMENT 'Rules as data: raw spellings mapped to standard values'
AS
SELECT * FROM VALUES
  ('category', 'baby care', 'Baby Care'),
  ('category', 'bakery', 'Bakery'),
  ('category', 'beverages', 'Beverages'),
  ('category', 'dairy and eggs', 'Dairy and Eggs'),
  ('category', 'fresh produce', 'Fresh Produce'),
  ('category', 'frozen foods', 'Frozen Foods'),
  ('category', 'health and wellness', 'Health and Wellness'),
  ('category', 'household cleaning', 'Household Cleaning'),
  ('category', 'meat and poultry', 'Meat and Poultry'),
  ('category', 'pantry staples', 'Pantry Staples'),
  ('category', 'personal care', 'Personal Care'),
  ('category', 'pet care', 'Pet Care'),
  ('category', 'seafood', 'Seafood'),
  ('category', 'snacks and confectionery', 'Snacks and Confectionery'),
  ('channel', 'in store', 'In-store'),
  ('channel', 'in-store', 'In-store'),
  ('channel', 'instore', 'In-store'),
  ('channel', 'online', 'Online'),
  ('channel', 'web', 'Online'),
  ('channel', 'web order', 'Online'),
  ('country', 'ec', 'Ecuador'),
  ('country', 'ecuador', 'Ecuador'),
  ('country', 'el salvador', 'El Salvador'),
  ('country', 'sv', 'El Salvador'),
  ('country', 'pa', 'Panama'),
  ('country', 'panama', 'Panama'),
  ('country', 'u.s.', 'United States'),
  ('country', 'united states', 'United States'),
  ('country', 'us', 'United States'),
  ('country', 'usa', 'United States'),
  ('country', 'zimbabwe', 'Zimbabwe'),
  ('country', 'zw', 'Zimbabwe'),
  ('is_perishable', 'false', 'N'),
  ('is_perishable', 'n', 'N'),
  ('is_perishable', 'no', 'N'),
  ('is_perishable', 'true', 'Y'),
  ('is_perishable', 'y', 'Y'),
  ('is_perishable', 'yes', 'Y'),
  ('order_status', 'canceled', 'Cancelled'),
  ('order_status', 'cancelled', 'Cancelled'),
  ('order_status', 'complete', 'Completed'),
  ('order_status', 'completed', 'Completed'),
  ('payment_method', 'bank transfer', 'Bank Transfer'),
  ('payment_method', 'bank xfer', 'Bank Transfer'),
  ('payment_method', 'card', 'Card'),
  ('payment_method', 'credit card', 'Card'),
  ('payment_method', 'debit card', 'Card'),
  ('payment_method', 'cash', 'Cash'),
  ('payment_method', 'digital wallet', 'Digital Wallet'),
  ('payment_method', 'e-wallet', 'Digital Wallet'),
  ('payment_method', 'wallet', 'Digital Wallet'),
  ('payment_method', 'mobile money', 'Mobile Money'),
  ('payment_method', 'mobilemoney', 'Mobile Money'),
  ('return_reason', 'changed mind', 'Changed mind'),
  ('return_reason', 'damaged or spoiled', 'Damaged or spoiled'),
  ('return_reason', 'damaged packaging', 'Damaged packaging'),
  ('return_reason', 'duplicate purchase', 'Duplicate purchase'),
  ('return_reason', 'expired or near expiry', 'Expired or near expiry'),
  ('return_reason', 'quality not as expected', 'Quality not as expected'),
  ('return_reason', 'wrong item', 'Wrong item')
AS t(domain, raw_value, standard_value);

-- COMMAND ----------

-- The exceptions table. IF NOT EXISTS keeps earlier exceptions if you run this notebook again.
CREATE TABLE IF NOT EXISTS ops.data_exceptions (
  detected_at   TIMESTAMP,
  batch_id      STRING,
  source_table  STRING,
  record_key    STRING,
  reason_code   STRING,
  action        STRING,
  reason_detail STRING,
  raw_row       STRING
)
COMMENT 'Rows removed (REMOVED), set aside (QUARANTINED) or kept with a warning (FLAGGED)';

-- COMMAND ----------

-- Three small tables that make every run visible.

CREATE TABLE IF NOT EXISTS ops.pipeline_config (
  batch_id      STRING,
  period_start  DATE,
  period_end    DATE,
  fail_on_check STRING,
  configured_at TIMESTAMP
)
COMMENT 'The settings of the current run. Always exactly one row';

CREATE TABLE IF NOT EXISTS ops.pipeline_run_log (
  batch_id  STRING,
  task_name STRING,
  event     STRING,
  detail    STRING,
  logged_at TIMESTAMP
)
COMMENT 'One line when a task starts and one when it succeeds';

CREATE TABLE IF NOT EXISTS ops.pipeline_check_results (
  batch_id   STRING,
  check_name STRING,
  expected   STRING,
  actual     STRING,
  result     STRING,
  checked_at TIMESTAMP
)
COMMENT 'Every quality check of every run: PASS, CHECK or SKIPPED';

-- COMMAND ----------

-- Step 5.1  The KPI contract: each number, its meaning and where it comes from.
CREATE OR REPLACE TABLE ops.kpi_contract
COMMENT 'Agreed definitions of the business KPIs'
AS
SELECT * FROM VALUES
  ('completed_orders', 'Orders with status Completed', 'count distinct order_id',
   'gold.vw_sales_lines'),
  ('units_sold', 'Units on sale lines', 'sum of quantity', 'gold.vw_sales_lines'),
  ('gross_sales', 'Quantity times unit price, before discounts', 'sum of gross_amount',
   'gold.vw_sales_lines'),
  ('discounts', 'Discounts given on sale lines', 'sum of discount_amount',
   'gold.vw_sales_lines'),
  ('net_sales', 'Gross sales minus discounts. Delivery fees are not included',
   'sum of net_amount', 'gold.vw_sales_lines'),
  ('approved_refunds', 'Refunds on approved returns', 'sum of refund_amount',
   'gold.vw_refunds_approved'),
  ('net_sales_after_returns', 'Net sales minus approved refunds',
   'net_sales minus approved_refunds', 'both views'),
  ('average_order_value', 'Net sales per completed order', 'net_sales / completed_orders',
   'gold.vw_sales_lines'),
  ('return_rate', 'Approved refunds as a share of net sales',
   'approved_refunds / net_sales', 'both views'),
  ('online_share', 'Share of completed orders placed online',
   'online orders / completed orders', 'gold.vw_sales_lines')
AS t(kpi_name, plain_definition, calculation, calculated_from);

-- COMMAND ----------

-- Step 5.2  The approved totals. Treat this as a signed Finance report: the truth to match.
CREATE OR REPLACE TABLE ops.kpi_approved_totals
COMMENT 'Finance-approved KPI totals used for reconciliation'
AS
SELECT * FROM VALUES
  ('completed_orders', 'all', 'all', 787824, 0.5),
  ('units_sold', 'all', 'all', 3860095, 0.5),
  ('gross_sales', 'all', 'all', 20028901.39, 0.005),
  ('discounts', 'all', 'all', 335623.78, 0.005),
  ('net_sales', 'all', 'all', 19693277.61, 0.005),
  ('approved_refunds', 'all', 'all', 423681.96, 0.005),
  ('net_sales_after_returns', 'all', 'all', 19269595.65, 0.005),
  ('average_order_value', 'all', 'all', 24.9971, 5e-05),
  ('return_rate', 'all', 'all', 0.021514, 5e-07),
  ('online_share', 'all', 'all', 0.195366, 5e-07),
  ('completed_orders', 'year', '2023', 245786, 0.5),
  ('net_sales', 'year', '2023', 5761712.92, 0.005),
  ('completed_orders', 'year', '2024', 263087, 0.5),
  ('net_sales', 'year', '2024', 6580278.18, 0.005),
  ('completed_orders', 'year', '2025', 278951, 0.5),
  ('net_sales', 'year', '2025', 7351286.51, 0.005),
  ('completed_orders', 'country', 'United States', 235780, 0.5),
  ('net_sales', 'country', 'United States', 6339644.77, 0.005),
  ('completed_orders', 'country', 'Ecuador', 155733, 0.5),
  ('net_sales', 'country', 'Ecuador', 3621367.28, 0.005),
  ('completed_orders', 'country', 'El Salvador', 134823, 0.5),
  ('net_sales', 'country', 'El Salvador', 3025281.86, 0.005),
  ('completed_orders', 'country', 'Panama', 135658, 0.5),
  ('net_sales', 'country', 'Panama', 3401743.81, 0.005),
  ('completed_orders', 'country', 'Zimbabwe', 125830, 0.5),
  ('net_sales', 'country', 'Zimbabwe', 3305239.89, 0.005)
AS t(kpi_name, slice_type, slice_value, approved_value, tolerance);

-- COMMAND ----------

-- Check your work. You should see all of these tables in ops.
SHOW TABLES IN ops;
