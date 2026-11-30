-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 04 Gold
-- MAGIC **Job task 4.** Builds the star schema and the two rule views from Week 4 Session 2. The calendar table now
-- MAGIC covers exactly the data window of the run.

-- COMMAND ----------

-- Work inside our catalog, and read this run's batch id from the run settings.
USE CATALOG freshroots_catalog;

DECLARE OR REPLACE VARIABLE current_batch STRING;
SET VAR current_batch = (SELECT batch_id FROM ops.pipeline_config);

-- COMMAND ----------

-- Write the first line of this task's story in the run log.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'gold', 'STARTED', CAST(NULL AS STRING), current_timestamp();

-- COMMAND ----------

-- Step 4.1  Five dimensions. Each gets a whole-number key, which Power BI joins quickly.

CREATE OR REPLACE TABLE gold.dim_date
COMMENT 'One row per calendar day in the data window'
AS
SELECT
  CAST(date_format(d, 'yyyyMMdd') AS INT) AS date_key,
  d                                       AS full_date,
  year(d)                                 AS year,
  quarter(d)                              AS quarter,
  month(d)                                AS month_number,
  date_format(d, 'MMMM')                  AS month_name,
  date_format(d, 'yyyy-MM')               AS year_month,
  dayofweek(d)                            AS day_of_week_number,
  date_format(d, 'EEEE')                  AS day_name,
  dayofweek(d) IN (1, 7)                  AS is_weekend
FROM (SELECT explode(sequence(period_start, period_end, INTERVAL 1 DAY)) AS d
      FROM ops.pipeline_config);

CREATE OR REPLACE TABLE gold.dim_store
COMMENT 'One row per store'
AS
SELECT row_number() OVER (ORDER BY store_id) AS store_key,
       store_id, store_name, country, city, store_format, open_date, floor_area_sqm
FROM silver.stores;

CREATE OR REPLACE TABLE gold.dim_customer
COMMENT 'One row per customer. No email or phone on purpose'
AS
SELECT
  row_number() OVER (ORDER BY customer_id) AS customer_key,
  customer_id, country, city, signup_date, loyalty_tier, signup_channel,
  -- Rule: age is measured at the end of 2025 as 2025 minus the birth year.
  CASE
    WHEN birth_date IS NULL THEN 'Unknown'
    WHEN 2025 - year(birth_date) < 25 THEN '18 to 24'
    WHEN 2025 - year(birth_date) < 35 THEN '25 to 34'
    WHEN 2025 - year(birth_date) < 45 THEN '35 to 44'
    WHEN 2025 - year(birth_date) < 55 THEN '45 to 54'
    WHEN 2025 - year(birth_date) < 65 THEN '55 to 64'
    ELSE '65 and over'
  END AS age_band
FROM silver.customers;

CREATE OR REPLACE TABLE gold.dim_product
COMMENT 'One row per product'
AS
SELECT row_number() OVER (ORDER BY product_id) AS product_key,
       product_id, sku, product_name, category, subcategory, brand, supplier,
       pack_size, unit_cost, unit_price AS list_price, is_perishable
FROM silver.products;

CREATE OR REPLACE TABLE gold.dim_order_profile
COMMENT 'How an order was placed and what became of it. Holds the sale rule'
AS
SELECT row_number() OVER (ORDER BY channel, fulfilment_type, order_status)
         AS order_profile_key,
       channel, fulfilment_type, order_status,
       order_status = 'Completed' AS counts_as_sale
FROM (SELECT DISTINCT channel, fulfilment_type, order_status FROM silver.orders);

-- COMMAND ----------

-- Step 4.2  Two fact tables. Each row points to its dimensions by key.
-- order_id stays on the fact as a degenerate dimension: it identifies the order.

CREATE OR REPLACE TABLE gold.fact_sales_line
COMMENT 'Grain: one product line in an order. Amounts in US dollars'
AS
SELECT
  i.order_item_id,
  i.order_id,
  CAST(date_format(o.order_date, 'yyyyMMdd') AS INT) AS date_key,
  c.customer_key,
  p.product_key,
  s.store_key,
  op.order_profile_key,
  i.quantity,
  i.unit_price,
  i.gross_amount,
  i.discount_amount,
  i.line_total AS net_amount
FROM silver.order_items i
JOIN silver.orders o ON o.order_id = i.order_id
JOIN gold.dim_customer c ON c.customer_id = o.customer_id
JOIN gold.dim_product p ON p.product_id = i.product_id
JOIN gold.dim_store s ON s.store_id = o.store_id
JOIN gold.dim_order_profile op
  ON op.channel = o.channel
 AND op.fulfilment_type = o.fulfilment_type
 AND op.order_status = o.order_status;

CREATE OR REPLACE TABLE gold.fact_returns
COMMENT 'Grain: one return request. is_approved is the refund rule'
AS
SELECT
  r.return_id,
  r.order_item_id,
  r.order_id,
  CAST(date_format(r.return_date, 'yyyyMMdd') AS INT) AS return_date_key,
  CAST(date_format(o.order_date, 'yyyyMMdd') AS INT)  AS order_date_key,
  c.customer_key,
  p.product_key,
  s.store_key,
  r.return_quantity,
  r.refund_amount,
  r.return_status,
  r.return_reason,
  r.return_status = 'Approved' AS is_approved
FROM silver.`returns` r
JOIN silver.order_items i ON i.order_item_id = r.order_item_id
JOIN silver.orders o ON o.order_id = i.order_id
JOIN gold.dim_customer c ON c.customer_id = o.customer_id
JOIN gold.dim_product p ON p.product_id = i.product_id
JOIN gold.dim_store s ON s.store_id = o.store_id;

-- COMMAND ----------

-- Step 4.3  Two rule views. They hold definitions, not answers.

-- Rule 1: a sale is a line from a completed order.
CREATE OR REPLACE VIEW gold.vw_sales_lines
COMMENT 'Sale lines only: lines from completed orders'
AS
SELECT f.*
FROM gold.fact_sales_line f
JOIN gold.dim_order_profile op ON op.order_profile_key = f.order_profile_key
WHERE op.counts_as_sale;

-- Rule 2: a refund counts only when the return is approved.
CREATE OR REPLACE VIEW gold.vw_refunds_approved
COMMENT 'Approved returns only'
AS
SELECT * FROM gold.fact_returns WHERE is_approved;

-- COMMAND ----------

-- Tell the run log this task succeeded.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'gold', 'SUCCEEDED',
       concat('fact_sales_line ',
              CAST((SELECT count(*) FROM gold.fact_sales_line) AS STRING), ' rows'),
       current_timestamp();
