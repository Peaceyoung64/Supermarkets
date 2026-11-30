-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 03 Silver
-- MAGIC **Job task 3.** Cleans the seven tables with the rules from Week 4 Session 2. One thing changed: the data
-- MAGIC window is no longer typed into the rule. The orders rule reads it from `ops.pipeline_config`.

-- COMMAND ----------

-- Work inside our catalog, and read this run's batch id from the run settings.
USE CATALOG freshroots_catalog;

DECLARE OR REPLACE VARIABLE current_batch STRING;
SET VAR current_batch = (SELECT batch_id FROM ops.pipeline_config);

-- COMMAND ----------

-- Write the first line of this task's story in the run log.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'silver', 'STARTED', CAST(NULL AS STRING), current_timestamp();

-- COMMAND ----------

-- SILVER: stores (20 rows). Small and tidy, so we clean it in one step.
CREATE OR REPLACE TABLE silver.stores
COMMENT 'Cleaned stores: standard country names, proper types'
AS
SELECT
  trim(b.store_id)                      AS store_id,
  trim(b.store_name)                    AS store_name,
  cm.standard_value                     AS country,
  initcap(trim(b.city))                 AS city,
  trim(b.store_format)                  AS store_format,
  ops.clean_date(b.open_date)           AS open_date,
  CAST(b.floor_area_sqm AS INT)         AS floor_area_sqm,
  current_batch                         AS _batch_id,
  current_timestamp()                   AS _loaded_at
FROM bronze.stores b
LEFT JOIN ops.value_map cm
  ON cm.domain = 'country' AND cm.raw_value = lower(trim(b.country));

-- COMMAND ----------

-- SILVER: customers
-- Step 1. Stage: clean, rank duplicates and test the rules. Nothing is saved yet.
CREATE OR REPLACE TEMP VIEW stg_customers AS
WITH typed AS (
  SELECT
    trim(b.customer_id)                     AS customer_id,
    initcap(trim(b.first_name))             AS first_name,
    initcap(trim(b.last_name))              AS last_name,
    CASE WHEN b.email LIKE '%@%' THEN trim(b.email) END AS email,  -- bad email: NULL
    trim(b.phone)                           AS phone,
    ops.clean_date(b.birth_date)            AS birth_date_read,
    ops.clean_date(b.signup_date)           AS signup_date,
    coalesce(cm.standard_value, sc.country) AS country,   -- missing country: use the city
    initcap(trim(b.city))                   AS city,
    initcap(trim(b.loyalty_tier))           AS loyalty_tier,
    trim(b.signup_channel)                  AS signup_channel,
    b.email IS NOT NULL AND b.email NOT LIKE '%@%' AS email_invalid,
    to_json(struct(b.*))                    AS raw_row
  FROM bronze.customers b
  LEFT JOIN ops.value_map cm
    ON cm.domain = 'country' AND cm.raw_value = lower(trim(b.country))
  LEFT JOIN silver.stores sc
    ON lower(sc.city) = lower(trim(b.city))
),
checked AS (
  SELECT
    t.*,
    -- Rule: a birth date must be after 1920 and at least 18 years before signup.
    CASE WHEN birth_date_read >= DATE '1920-01-01'
          AND birth_date_read <= add_months(signup_date, -216)
         THEN birth_date_read END               AS birth_date,
    row_number() OVER (PARTITION BY customer_id ORDER BY raw_row) AS dup_rank
  FROM typed t
)
SELECT *, (birth_date_read IS NOT NULL AND birth_date IS NULL) AS birth_date_impossible
FROM checked;

-- Step 2. Clear earlier exceptions for this table, so this cell is safe to rerun.
DELETE FROM ops.data_exceptions WHERE source_table = 'customers';

-- Step 3. Log every row we remove or flag. The original row is kept as text.
INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'customers', customer_id,
       'DUPLICATE_ROW', 'REMOVED', 'Exact copy of another row with the same key', raw_row
FROM stg_customers WHERE dup_rank > 1
UNION ALL
SELECT current_timestamp(), current_batch, 'customers', customer_id,
       'FLAG_BIRTH_DATE_IMPOSSIBLE', 'FLAGGED', 'Birth date set to NULL, row kept', raw_row
FROM stg_customers WHERE dup_rank = 1 AND birth_date_impossible
UNION ALL
SELECT current_timestamp(), current_batch, 'customers', customer_id,
       'FLAG_EMAIL_INVALID', 'FLAGGED', 'Email set to NULL, row kept', raw_row
FROM stg_customers WHERE dup_rank = 1 AND email_invalid;

-- Step 4. Save the good rows as the Silver table.
CREATE OR REPLACE TABLE silver.customers
COMMENT 'Cleaned customers: typed, standardised, de-duplicated'
AS
SELECT customer_id, first_name, last_name, email, phone, birth_date, country, city,
       signup_date, loyalty_tier, signup_channel,
       current_batch AS _batch_id, current_timestamp() AS _loaded_at
FROM stg_customers
WHERE dup_rank = 1;

-- COMMAND ----------

-- SILVER: products
CREATE OR REPLACE TEMP VIEW stg_products AS
WITH sub_to_cat AS (
  -- A product with no category can borrow it from its subcategory.
  SELECT trim(p.subcategory) AS subcategory, max(m.standard_value) AS category
  FROM bronze.products p
  JOIN ops.value_map m
    ON m.domain = 'category' AND m.raw_value = lower(trim(p.category))
  GROUP BY trim(p.subcategory)
),
typed AS (
  SELECT
    trim(b.product_id)                              AS product_id,
    trim(b.sku)                                     AS sku,
    regexp_replace(trim(b.product_name), ' +', ' ') AS product_name,
    coalesce(cm.standard_value, sc.category)        AS category,
    trim(b.subcategory)                             AS subcategory,
    trim(b.brand)                                   AS brand,
    trim(b.supplier)                                AS supplier,
    trim(b.pack_size)                               AS pack_size,
    ops.clean_money(b.unit_cost)                    AS unit_cost,
    ops.clean_money(b.unit_price)                   AS unit_price,
    pm.standard_value                               AS is_perishable,
    to_json(struct(b.*))                            AS raw_row
  FROM bronze.products b
  LEFT JOIN ops.value_map cm
    ON cm.domain = 'category' AND cm.raw_value = lower(trim(b.category))
  LEFT JOIN sub_to_cat sc ON sc.subcategory = trim(b.subcategory)
  LEFT JOIN ops.value_map pm
    ON pm.domain = 'is_perishable' AND pm.raw_value = lower(trim(b.is_perishable))
)
SELECT t.*, row_number() OVER (PARTITION BY product_id ORDER BY raw_row) AS dup_rank
FROM typed t;

DELETE FROM ops.data_exceptions WHERE source_table = 'products';

INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'products', product_id,
       'DUPLICATE_ROW', 'REMOVED', 'Exact copy of another row with the same key', raw_row
FROM stg_products WHERE dup_rank > 1;

CREATE OR REPLACE TABLE silver.products
COMMENT 'Cleaned products: typed prices, standard categories, de-duplicated'
AS
SELECT product_id, sku, product_name, category, subcategory, brand, supplier, pack_size,
       unit_cost, unit_price, is_perishable,
       current_batch AS _batch_id, current_timestamp() AS _loaded_at
FROM stg_products
WHERE dup_rank = 1;

-- COMMAND ----------

-- SILVER: orders
CREATE OR REPLACE TEMP VIEW stg_orders AS
WITH typed AS (
  SELECT
    trim(b.order_id)                      AS order_id,
    trim(b.customer_id)                   AS customer_id,
    trim(b.store_id)                      AS store_id,
    ops.clean_timestamp(b.order_timestamp) AS order_ts,
    -- A missing channel is rebuilt from the fulfilment type.
    coalesce(ch.standard_value,
             CASE WHEN trim(b.fulfilment_type) = 'In-store' THEN 'In-store'
                  WHEN trim(b.fulfilment_type) IN ('Home Delivery', 'Store Pickup')
                  THEN 'Online' END)      AS channel,
    trim(b.fulfilment_type)               AS fulfilment_type,
    st.standard_value                     AS order_status,
    ops.clean_money(b.delivery_fee)       AS delivery_fee,
    ops.clean_money(b.order_total)        AS order_total,
    to_json(struct(b.*))                  AS raw_row
  FROM bronze.orders b
  LEFT JOIN ops.value_map ch
    ON ch.domain = 'channel' AND ch.raw_value = lower(trim(b.channel))
  LEFT JOIN ops.value_map st
    ON st.domain = 'order_status' AND st.raw_value = lower(trim(b.order_status))
)
SELECT
  t.*,
  CAST(t.order_ts AS DATE) AS order_date,
  row_number() OVER (PARTITION BY t.order_id ORDER BY t.raw_row) AS dup_rank,
  -- The FIRST rule that matches wins. NULL means the row is good.
  CASE
    WHEN t.customer_id IS NULL THEN 'NULL_CUSTOMER_ID'
    WHEN c.customer_id IS NULL THEN 'ORPHAN_CUSTOMER_ID'
    WHEN t.store_id IS NULL THEN 'NULL_STORE_ID'
    WHEN s.store_id IS NULL THEN 'ORPHAN_STORE_ID'
    -- The data window comes from the run settings, not from the code.
    WHEN t.order_ts IS NULL
      OR CAST(t.order_ts AS DATE) < (SELECT period_start FROM ops.pipeline_config)
      OR CAST(t.order_ts AS DATE) > (SELECT period_end FROM ops.pipeline_config)
    THEN 'ORDER_DATE_OUT_OF_RANGE'
    WHEN t.order_total IS NULL OR t.order_total <= 0 THEN 'ORDER_TOTAL_NOT_POSITIVE'
  END AS reject_reason
FROM typed t
LEFT JOIN silver.customers c ON c.customer_id = t.customer_id
LEFT JOIN silver.stores s ON s.store_id = t.store_id;

DELETE FROM ops.data_exceptions WHERE source_table = 'orders';

INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'orders', coalesce(order_id, '(no key)'),
       'DUPLICATE_ROW', 'REMOVED', 'Exact copy of another row with the same key', raw_row
FROM stg_orders WHERE dup_rank > 1
UNION ALL
SELECT current_timestamp(), current_batch, 'orders', coalesce(order_id, '(no key)'),
       reject_reason, 'QUARANTINED', 'Order failed a validity rule', raw_row
FROM stg_orders WHERE dup_rank = 1 AND reject_reason IS NOT NULL;

CREATE OR REPLACE TABLE silver.orders
COMMENT 'Valid orders: typed, standardised, de-duplicated'
AS
SELECT order_id, customer_id, store_id, order_ts, order_date, channel, fulfilment_type,
       order_status, delivery_fee, order_total,
       current_batch AS _batch_id, current_timestamp() AS _loaded_at
FROM stg_orders
WHERE dup_rank = 1 AND reject_reason IS NULL;

-- COMMAND ----------

-- SILVER: order_items
CREATE OR REPLACE TEMP VIEW stg_order_items AS
WITH typed AS (
  SELECT
    trim(b.order_item_id)                AS order_item_id,
    trim(b.order_id)                     AS order_id,
    trim(b.product_id)                   AS product_id,
    ops.clean_int(b.quantity)            AS quantity,
    ops.clean_money(b.unit_price)        AS unit_price,
    -- A blank discount means no discount.
    coalesce(ops.clean_money(b.discount_amount), 0) AS discount_amount,
    to_json(struct(b.*))                 AS raw_row
  FROM bronze.order_items b
)
SELECT
  t.*,
  row_number() OVER (PARTITION BY t.order_item_id ORDER BY t.raw_row) AS dup_rank,
  CASE
    WHEN t.quantity IS NULL THEN 'QUANTITY_NULL'
    WHEN t.quantity <= 0 THEN 'QUANTITY_NOT_POSITIVE'
    WHEN t.unit_price IS NULL THEN 'UNIT_PRICE_NULL'
    WHEN t.discount_amount < 0 THEN 'DISCOUNT_NEGATIVE'
    WHEN t.discount_amount > t.quantity * t.unit_price THEN 'DISCOUNT_EXCEEDS_GROSS'
    WHEN o.order_id IS NULL THEN 'ORPHAN_ORDER_ID'
    WHEN p.product_id IS NULL THEN 'ORPHAN_PRODUCT_ID'
  END AS reject_reason
FROM typed t
LEFT JOIN silver.orders o ON o.order_id = t.order_id
LEFT JOIN silver.products p ON p.product_id = t.product_id;

DELETE FROM ops.data_exceptions WHERE source_table = 'order_items';

INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'order_items', order_item_id,
       'DUPLICATE_ROW', 'REMOVED', 'Exact copy of another row with the same key', raw_row
FROM stg_order_items WHERE dup_rank > 1
UNION ALL
SELECT current_timestamp(), current_batch, 'order_items', order_item_id,
       reject_reason, 'QUARANTINED', 'Order line failed a validity rule', raw_row
FROM stg_order_items WHERE dup_rank = 1 AND reject_reason IS NOT NULL;

CREATE OR REPLACE TABLE silver.order_items
COMMENT 'Valid order lines. line_total is calculated: gross minus discount'
AS
SELECT order_item_id, order_id, product_id, quantity, unit_price, discount_amount,
       quantity * unit_price                   AS gross_amount,
       quantity * unit_price - discount_amount AS line_total,
       current_batch AS _batch_id, current_timestamp() AS _loaded_at
FROM stg_order_items
WHERE dup_rank = 1 AND reject_reason IS NULL;

-- COMMAND ----------

-- SILVER: payments
CREATE OR REPLACE TEMP VIEW stg_payments AS
WITH typed AS (
  SELECT
    trim(b.payment_id)                AS payment_id,
    trim(b.order_id)                  AS order_id,
    pm.standard_value                 AS payment_method,
    ops.clean_date(b.payment_date)    AS payment_date,
    ops.clean_money(b.amount)         AS amount,
    initcap(trim(b.payment_status))   AS payment_status,
    to_json(struct(b.*))              AS raw_row
  FROM bronze.payments b
  LEFT JOIN ops.value_map pm
    ON pm.domain = 'payment_method' AND pm.raw_value = lower(trim(b.payment_method))
)
SELECT
  t.*,
  row_number() OVER (PARTITION BY t.payment_id ORDER BY t.raw_row) AS dup_rank,
  CASE
    WHEN t.amount IS NULL THEN 'AMOUNT_NULL'
    WHEN t.amount < 0 THEN 'AMOUNT_NEGATIVE'
    WHEN o.order_id IS NULL THEN 'ORPHAN_ORDER_ID'
  END AS reject_reason
FROM typed t
LEFT JOIN silver.orders o ON o.order_id = t.order_id;

DELETE FROM ops.data_exceptions WHERE source_table = 'payments';

INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'payments', payment_id,
       'DUPLICATE_ROW', 'REMOVED', 'Exact copy of another row with the same key', raw_row
FROM stg_payments WHERE dup_rank > 1
UNION ALL
SELECT current_timestamp(), current_batch, 'payments', payment_id,
       reject_reason, 'QUARANTINED', 'Payment failed a validity rule', raw_row
FROM stg_payments WHERE dup_rank = 1 AND reject_reason IS NOT NULL;

CREATE OR REPLACE TABLE silver.payments
COMMENT 'Valid payments: standard methods, real dates and amounts'
AS
SELECT payment_id, order_id, payment_method, payment_date, amount, payment_status,
       current_batch AS _batch_id, current_timestamp() AS _loaded_at
FROM stg_payments
WHERE dup_rank = 1 AND reject_reason IS NULL;

-- A payment mismatch is FLAGGED, not quarantined: the order is real, the money is not.
INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'payments', o.order_id,
       'FLAG_PAYMENT_TOTAL_MISMATCH', 'FLAGGED',
       concat('Order total ', CAST(o.order_total AS STRING), ' but payments add up to ',
              CAST(coalesce(p.paid, 0) AS STRING)), CAST(NULL AS STRING)
FROM silver.orders o
LEFT JOIN (SELECT order_id, sum(amount) AS paid FROM silver.payments GROUP BY order_id) p
  ON p.order_id = o.order_id
WHERE coalesce(p.paid, 0) <> o.order_total;

-- COMMAND ----------

-- SILVER: returns
CREATE OR REPLACE TEMP VIEW stg_returns AS
WITH typed AS (
  SELECT
    trim(b.return_id)                    AS return_id,
    trim(b.order_item_id)                AS order_item_id,
    ops.clean_date(b.return_date)        AS return_date,
    -- A missing reason becomes 'Not provided'.
    coalesce(rr.standard_value,
             CASE WHEN b.return_reason IS NULL THEN 'Not provided'
                  ELSE trim(b.return_reason) END) AS return_reason,
    ops.clean_int(b.return_quantity)     AS return_quantity,
    ops.clean_money(b.refund_amount)     AS refund_amount,
    initcap(trim(b.return_status))       AS return_status,
    to_json(struct(b.*))                 AS raw_row
  FROM bronze.`returns` b
  LEFT JOIN ops.value_map rr
    ON rr.domain = 'return_reason' AND rr.raw_value = lower(trim(b.return_reason))
)
SELECT
  t.*,
  i.order_id,
  row_number() OVER (PARTITION BY t.return_id ORDER BY t.raw_row) AS dup_rank,
  CASE
    WHEN i.order_item_id IS NULL THEN 'ORPHAN_ORDER_ITEM_ID'
    WHEN t.refund_amount > i.line_total THEN 'REFUND_EXCEEDS_LINE_TOTAL'
    WHEN t.return_date < o.order_date THEN 'RETURN_BEFORE_ORDER_DATE'
    WHEN t.return_quantity > i.quantity THEN 'RETURN_QTY_EXCEEDS_SOLD'
  END AS reject_reason
FROM typed t
LEFT JOIN silver.order_items i ON i.order_item_id = t.order_item_id
LEFT JOIN silver.orders o ON o.order_id = i.order_id;

DELETE FROM ops.data_exceptions WHERE source_table = 'returns';

INSERT INTO ops.data_exceptions
SELECT current_timestamp(), current_batch, 'returns', return_id,
       'DUPLICATE_ROW', 'REMOVED', 'Exact copy of another row with the same key', raw_row
FROM stg_returns WHERE dup_rank > 1
UNION ALL
SELECT current_timestamp(), current_batch, 'returns', return_id,
       reject_reason, 'QUARANTINED', 'Return failed a validity rule', raw_row
FROM stg_returns WHERE dup_rank = 1 AND reject_reason IS NOT NULL;

CREATE OR REPLACE TABLE silver.`returns`
COMMENT 'Valid returns that match a real order line'
AS
SELECT return_id, order_item_id, order_id, return_date, return_reason, return_quantity,
       refund_amount, return_status,
       current_batch AS _batch_id, current_timestamp() AS _loaded_at
FROM stg_returns
WHERE dup_rank = 1 AND reject_reason IS NULL;

-- COMMAND ----------

-- Tell the run log this task succeeded.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'silver', 'SUCCEEDED',
       concat('orders ', CAST((SELECT count(*) FROM silver.orders) AS STRING),
              ', exceptions ',
              CAST((SELECT count(*) FROM ops.data_exceptions) AS STRING)),
       current_timestamp();
