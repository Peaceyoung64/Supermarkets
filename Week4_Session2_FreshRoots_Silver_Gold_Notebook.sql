-- Databricks notebook source
-- MAGIC %md
-- MAGIC # FreshRoots Lakehouse
-- MAGIC ## Week 4, Session 2: From raw to trusted (Silver and Gold)
-- MAGIC
-- MAGIC **The story.** Last session we found the mess: copies, missing values, dollar signs inside numbers, orders that point to customers who do not exist. Today we fix what can be fixed, set aside what cannot, and build the model the business will actually use. At the end, the three managers get one set of numbers that match, to the cent.
-- MAGIC
-- MAGIC **What you will build**
-- MAGIC - Cleaning rules written once as reusable functions and mapping tables
-- MAGIC - Seven Silver tables: typed, standardised, de-duplicated
-- MAGIC - One exceptions table that records every row we remove, quarantine or flag
-- MAGIC - A Gold star schema for Power BI: two fact tables, five dimensions, two rule views
-- MAGIC - A KPI contract, and a reconciliation that proves the numbers
-- MAGIC
-- MAGIC **Three words to keep in mind**
-- MAGIC | Outcome | Meaning |
-- MAGIC |---|---|
-- MAGIC | REMOVED | An exact duplicate. We keep one copy |
-- MAGIC | QUARANTINED | An invalid row. It is set aside, with the original kept as text |
-- MAGIC | FLAGGED | A suspicious value. We fix or flag it, and keep the row |
-- MAGIC
-- MAGIC **How to use this notebook.** Run the cells from top to bottom with Shift + Enter. If your session restarts, run the two setup cells again, then continue where you stopped.

-- COMMAND ----------

-- Step 0.1  Work inside our catalog. Every table name below is then just schema.table.
USE CATALOG freshroots_catalog;

-- Step 0.2  A batch id for this run. Every exception we log will carry it.
DECLARE OR REPLACE VARIABLE current_batch STRING;
SET VAR current_batch =
  concat('batch_', date_format(current_timestamp(), 'yyyyMMdd_HHmmss'));

SELECT current_batch AS this_run_batch_id;

-- COMMAND ----------

-- Step 0.3  Is Bronze still where we left it? You should see 7 tables and 4,290,244 rows.
SELECT count(*) AS bronze_tables
FROM information_schema.tables
WHERE table_schema = 'bronze' AND table_name IN
  ('stores', 'customers', 'products', 'orders', 'order_items', 'payments', 'returns');

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 1: Write the rules once
-- MAGIC A cleaning rule that is copied into seven places will eventually be wrong in one of them. So we write each rule **once**, and reuse it.
-- MAGIC
-- MAGIC - **Functions** turn messy text into clean values: money, whole numbers, dates and timestamps.
-- MAGIC - A **mapping table** lists every spelling we have seen and the one standard value it should become. Analysts can read it and extend it without touching code.
-- MAGIC - An **exceptions table** is the single place where we record everything we remove, quarantine or flag.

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

-- Step 1.2  Test the functions on the ugly values we found in Bronze.
-- Every column should show a clean value. Nothing should be NULL.
SELECT
  ops.clean_money('$1,234.56')               AS money,
  ops.clean_int('2.0')                       AS whole_number,
  ops.clean_date('05/03/2024')               AS date_day_first,
  ops.clean_date('March 05, 1984')           AS date_with_month_name,
  ops.clean_timestamp('05-Mar-2024 14:22:10') AS timestamp_with_month_name;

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

-- Step 1.4  How many spellings do we cover in each domain?
SELECT domain, count(*) AS spellings, count(DISTINCT standard_value) AS standard_values
FROM ops.value_map
GROUP BY domain
ORDER BY domain;

-- COMMAND ----------

-- Step 1.5  The exceptions table: one place for everything we remove, quarantine or flag.
-- raw_row keeps the ORIGINAL row as text, so nothing is ever lost.
CREATE OR REPLACE TABLE ops.data_exceptions (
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

-- MAGIC %md
-- MAGIC # Part 2: Build the Silver layer
-- MAGIC Every Silver table follows the same four steps, so once you understand one, you understand all seven:
-- MAGIC
-- MAGIC 1. **Stage.** Clean the values, rank the duplicates and test the rules. Nothing is saved yet.
-- MAGIC 2. **Clear** any earlier exceptions for this table, so the cell is safe to run again.
-- MAGIC 3. **Log.** Write one line to the exceptions table for every row removed, quarantined or flagged.
-- MAGIC 4. **Save.** Keep only the good rows as the Silver table.
-- MAGIC
-- MAGIC The order matters. Orders need valid customers and stores, order lines need valid orders and products, and returns need valid order lines. That is why we build the small tables first.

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

-- MAGIC %md
-- MAGIC ## 2A. Watch me: customers
-- MAGIC Look at how the missing country is repaired from the city, and how an impossible birth date is flagged but the customer is kept.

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

-- MAGIC %md
-- MAGIC ## 2B. Your turn: orders, order lines, payments and returns
-- MAGIC Same four steps, with tougher rules. Each rule that rejects a row has a **reason code**. Read the `CASE` block in each cell: the **first** rule that matches wins, so the order of the rules matters.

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
    WHEN t.order_ts IS NULL
      OR CAST(t.order_ts AS DATE) < DATE '2023-01-01'
      OR CAST(t.order_ts AS DATE) > DATE '2025-12-31' THEN 'ORDER_DATE_OUT_OF_RANGE'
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

-- MAGIC %md
-- MAGIC # Part 3: Prove Silver before you build on it
-- MAGIC Nothing may vanish silently. For every table, this must hold:
-- MAGIC
-- MAGIC **Bronze rows = Silver rows + duplicates removed + rows quarantined**
-- MAGIC
-- MAGIC If the two sides do not balance, a rule is wrong. This is the first layer of reconciliation.

-- COMMAND ----------

-- Step 3.1  ROW RECONCILIATION. Every line should say BALANCED.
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
         count_if(action = 'REMOVED')     AS duplicates_removed,
         count_if(action = 'QUARANTINED') AS quarantined
  FROM ops.data_exceptions
  GROUP BY source_table
)
SELECT
  b.table_name,
  b.n                                AS bronze_rows,
  coalesce(e.duplicates_removed, 0)  AS duplicates_removed,
  coalesce(e.quarantined, 0)         AS quarantined,
  s.n                                AS silver_rows,
  IF(b.n = s.n + coalesce(e.duplicates_removed, 0) + coalesce(e.quarantined, 0),
     'BALANCED', 'CHECK')            AS result
FROM bronze_rows b
JOIN silver_rows s ON s.table_name = b.table_name
LEFT JOIN exceptions e ON e.table_name = b.table_name
ORDER BY b.n;

-- COMMAND ----------

-- Step 3.2  What did we find? Every exception, grouped by table and reason.
SELECT source_table, reason_code, action, count(*) AS rows
FROM ops.data_exceptions
GROUP BY source_table, reason_code, action
ORDER BY source_table, rows DESC;

-- COMMAND ----------

-- Step 3.3  Open some quarantined rows. The original is kept as text.
SELECT source_table, record_key, reason_code, raw_row
FROM ops.data_exceptions
WHERE action = 'QUARANTINED'
LIMIT 5;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 4: Build the Gold star schema
-- MAGIC Gold does not answer questions. Gold **defines the business rules** so that everyone who answers questions starts from the same definitions.
-- MAGIC
-- MAGIC The model is a **star schema** for Power BI: facts in the middle (things that happened), dimensions around them (who, what, where, when).
-- MAGIC
-- MAGIC | Table | Grain (one row is...) |
-- MAGIC |---|---|
-- MAGIC | `fact_sales_line` | one product line inside an order |
-- MAGIC | `fact_returns` | one return request |
-- MAGIC | `dim_date` | one calendar day |
-- MAGIC | `dim_store` | one store |
-- MAGIC | `dim_customer` | one customer |
-- MAGIC | `dim_product` | one product |
-- MAGIC | `dim_order_profile` | one combination of channel, fulfilment type and order status |
-- MAGIC
-- MAGIC Two **rule views** hold the business rules: *a sale is a line from a completed order*, and *a refund counts only when approved*. We keep personal contact details (email, phone) out of Gold on purpose.

-- COMMAND ----------

-- Step 4.1  Five dimensions. Each gets a whole-number key, which Power BI joins quickly.

CREATE OR REPLACE TABLE gold.dim_date
COMMENT 'One row per calendar day, 2023 to 2025'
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
FROM (SELECT explode(sequence(DATE '2023-01-01', DATE '2025-12-31', INTERVAL 1 DAY)) AS d);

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

-- Step 4.4  Check the shape of Gold. Compare each count with the expected column.
SELECT table_name, rows, expected, IF(rows = expected, 'PASS', 'CHECK') AS result
FROM (
  SELECT 'dim_date' AS table_name, count(*) AS rows, 1096 AS expected FROM gold.dim_date
  UNION ALL SELECT 'dim_store', count(*), 20 FROM gold.dim_store
  UNION ALL SELECT 'dim_customer', count(*), 150000 FROM gold.dim_customer
  UNION ALL SELECT 'dim_product', count(*), 3000 FROM gold.dim_product
  UNION ALL SELECT 'dim_order_profile', count(*), 6
    FROM gold.dim_order_profile
  UNION ALL SELECT 'fact_sales_line', count(*), 2399619
    FROM gold.fact_sales_line
  UNION ALL SELECT 'fact_returns', count(*), 60502 FROM gold.fact_returns
);

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 5: The KPI contract and the reconciliation
-- MAGIC A **KPI contract** is a short, signed agreement about what each number means. It ends the argument from the story: when Finance, Operations and Sales say "orders", they now mean the same thing.
-- MAGIC
-- MAGIC Then we prove it. **Finance has signed off a set of approved totals.** Our Gold layer, built from raw files, must reproduce them exactly. If a number does not match, the reconciliation points to the rule that is wrong.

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

-- Step 5.3  KPI RECONCILIATION. Gold numbers are compared with the approved totals.
-- Every line should say PASS. A CHECK points to the rule that needs a second look.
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
)
SELECT
  a.kpi_name, a.slice_type, a.slice_value, a.approved_value, v.gold_value,
  IF(abs(v.gold_value - a.approved_value) <= a.tolerance, 'PASS', 'CHECK') AS result
FROM ops.kpi_approved_totals a
LEFT JOIN gold_values v
  ON v.kpi_name = a.kpi_name AND v.slice_type = a.slice_type
 AND v.slice_value = a.slice_value
ORDER BY a.slice_type, a.kpi_name, a.slice_value;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC ## If a line says CHECK
-- MAGIC Do not guess. Follow the trail:
-- MAGIC 1. **Row reconciliation (Step 3.1).** Does every table say BALANCED? If not, fix that first.
-- MAGIC 2. **Exceptions by reason (Step 3.2).** Compare with the counts in your study guide. A reason with the wrong count points to the rule to inspect.
-- MAGIC 3. **Rule views (Step 4.3).** Is the sale rule filtering on completed orders only?
-- MAGIC 4. **Rerun the Silver cell** for the table you suspect. Every cell is safe to rerun.

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 6: Optional stretch, connect Power BI
-- MAGIC The Gold tables are a ready-made star schema. If you have Power BI Desktop, connect to your Databricks workspace, load the seven Gold tables, and let Power BI detect the relationships. Then rebuild just **net sales** and **completed orders**. If your report matches the approved totals, you have proved the numbers on a second platform.
-- MAGIC
-- MAGIC # Wrap-up
-- MAGIC **Checklist before you leave**
-- MAGIC - All seven tables say BALANCED in the row reconciliation
-- MAGIC - The exceptions table holds removed, quarantined and flagged rows with the original kept as text
-- MAGIC - The star schema has 5 dimensions, 2 fact tables and 2 rule views
-- MAGIC - Every line of the KPI reconciliation says PASS
-- MAGIC
-- MAGIC **Next week:** we automate this notebook as a job with parameters, and begin the tools your agent will use.

-- COMMAND ----------

-- OPTIONAL RESET. Only use this to rebuild Silver and Gold from nothing.
-- To use it, delete the two dashes at the start of each line, then run the cell.
-- DROP SCHEMA IF EXISTS silver CASCADE;
-- DROP SCHEMA IF EXISTS gold CASCADE;
SELECT 'Reset is switched off. Nothing was changed.' AS note;
