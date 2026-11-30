-- Databricks notebook source
-- MAGIC %md
-- MAGIC # FreshRoots Lakehouse
-- MAGIC ## Week 4, Session 1: Governed storage and the Bronze layer
-- MAGIC
-- MAGIC **The story.** FreshRoots Supermarkets runs 20 stores across 5 countries. Every Monday, three managers report three different order counts, and nobody can say which one is right. Our job this week is to build one trusted place where the numbers come from.
-- MAGIC
-- MAGIC **What you will build in this notebook**
-- MAGIC - A governed home for the data: one catalog, five schemas and one volume
-- MAGIC - A Bronze layer: seven raw tables, kept exactly as they arrived, with a trail that shows where every row came from
-- MAGIC - A reusable quality profile that you can point at any Bronze table
-- MAGIC
-- MAGIC **How to use this notebook**
-- MAGIC 1. Run the cells from top to bottom. Click a cell, then press Shift + Enter.
-- MAGIC 2. Read the grey comments inside each cell. They explain what each line does.
-- MAGIC 3. Do not rename the tables. Later sessions depend on these exact names.
-- MAGIC 4. If a cell shows a red error, read the message, then check the Common Errors table in your study guide.
-- MAGIC
-- MAGIC **If creating the catalog is not allowed on your workspace:** use the built-in `workspace` catalog instead. Press Ctrl + H (Find and Replace), replace `freshroots_catalog` with `workspace` everywhere, and skip the `CREATE CATALOG` cell.

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 1: Build the structure
-- MAGIC Before we move a single box into the storeroom, we decide how the building is laid out.
-- MAGIC
-- MAGIC | Object | Plain meaning | In FreshRoots |
-- MAGIC |---|---|---|
-- MAGIC | Catalog | The whole building | `freshroots_catalog` |
-- MAGIC | Schema | A floor of the building | landing, bronze, silver, gold, ops |
-- MAGIC | Volume | A storeroom for files | `raw_files` on the landing floor |
-- MAGIC | Table | A shelf of organised data | for example `bronze.orders` |

-- COMMAND ----------

-- Step 1.1  Create the catalog: the top level of our governed lakehouse.
-- IF NOT EXISTS makes it safe to run this cell more than once.
CREATE CATALOG IF NOT EXISTS freshroots_catalog
COMMENT 'FreshRoots Supermarkets: governed lakehouse for sales and returns analytics';

-- COMMAND ----------

-- Step 1.2  Tell Databricks we are working inside our new catalog.
USE CATALOG freshroots_catalog;

-- COMMAND ----------

-- Step 1.3  Create the five schemas (the floors of the building).
-- Each COMMENT is documentation that anyone browsing the catalog can read.

CREATE SCHEMA IF NOT EXISTS freshroots_catalog.landing
COMMENT 'Raw files exactly as they arrive. Nothing is changed here.';

CREATE SCHEMA IF NOT EXISTS freshroots_catalog.bronze
COMMENT 'Bronze layer: raw copies of each source, kept as text with a paper trail.';

CREATE SCHEMA IF NOT EXISTS freshroots_catalog.silver
COMMENT 'Silver layer: cleaned, typed and de-duplicated data. Built in Session 2.';

CREATE SCHEMA IF NOT EXISTS freshroots_catalog.gold
COMMENT 'Gold layer: business-ready facts, dimensions and views. Built in Session 2.';

CREATE SCHEMA IF NOT EXISTS freshroots_catalog.ops
COMMENT 'Operations: data quality profiles, key lists and run logs.';

-- COMMAND ----------

-- Step 1.4  Check your work. You should see landing, bronze, silver, gold and ops.
-- (default and information_schema appear too. Databricks creates those itself.)
SHOW SCHEMAS IN freshroots_catalog;

-- COMMAND ----------

-- Step 1.5  Create the volume: a storeroom inside the landing schema for our CSV files.
CREATE VOLUME IF NOT EXISTS freshroots_catalog.landing.raw_files
COMMENT 'Landing area for the seven FreshRoots source files';

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 2: Upload the files
-- MAGIC Now we stock the storeroom.
-- MAGIC
-- MAGIC 1. In the left menu, click **Catalog**.
-- MAGIC 2. Open **freshroots_catalog**, then **landing**, then **raw_files**.
-- MAGIC 3. Click **Upload to this volume** and select all 7 CSV files: stores, customers, products, orders, order_items, payments and returns.
-- MAGIC 4. Keep the file names exactly as they are. Wait until all 7 show as uploaded.
-- MAGIC
-- MAGIC Then run the next cell to check that all seven files arrived.

-- COMMAND ----------

-- Step 2.1  List everything in the volume. You should see exactly 7 files.
LIST '/Volumes/freshroots_catalog/landing/raw_files/';

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 3: Look before you load
-- MAGIC Good analysts open the file and look at it before they load it.
-- MAGIC
-- MAGIC The next cells let Databricks read the file and **guess** the column types. This is fine for a quick look.
-- MAGIC Notice what the guess does with messy columns. That is exactly why we will not trust guessing in Bronze.

-- COMMAND ----------

-- Step 3.1  Peek at the first 20 rows of the orders file. Nothing is saved.
SELECT *
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/orders.csv',
  format => 'csv',
  header => true
)
LIMIT 20;

-- COMMAND ----------

-- Step 3.2  Peek at the order lines. Look closely at the unit_price column.
SELECT *
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/order_items.csv',
  format => 'csv',
  header => true
)
LIMIT 20;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 4: Build the Bronze layer
-- MAGIC
-- MAGIC Bronze has one job: keep a faithful copy of what arrived.
-- MAGIC
-- MAGIC **Why every column is text.** The raw files contain values like `$4.99` and `05-Mar-2024`. If Bronze forced them into numbers or dates, the bad values would quietly turn into blanks and we would lose the evidence. So Bronze keeps everything as text, and Silver (Session 2) makes the typing decisions on purpose.
-- MAGIC
-- MAGIC **Why we name the schema ourselves.** Letting Databricks guess is convenient but changes from file to file. An explicit schema means the same columns, in the same order, every single time.
-- MAGIC
-- MAGIC **Ingestion metadata.** Every Bronze row also gets four extra columns that act as a paper trail:
-- MAGIC
-- MAGIC | Column | What it tells you |
-- MAGIC |---|---|
-- MAGIC | `_ingested_at` | When this row was loaded |
-- MAGIC | `_source_file` | Which file it came from |
-- MAGIC | `_source_file_modified_at` | When that file was last changed |
-- MAGIC | `_batch_id` | Which run loaded it |
-- MAGIC
-- MAGIC There is one more safety net, `_rescued_data`. If a row does not fit the schema, the leftovers are kept there instead of being thrown away.

-- COMMAND ----------

-- Step 4.1  Create a batch id for this run. Every table we load now carries it.
-- A variable is a named value that all the cells below can use.
DECLARE OR REPLACE VARIABLE current_batch STRING;

SET VAR current_batch =
  concat('batch_', date_format(current_timestamp(), 'yyyyMMdd_HHmmss'));

SELECT current_batch AS this_run_batch_id;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC ## 4A. Watch me: the first three tables
-- MAGIC We will build `stores`, `customers` and `products` together. Read each cell before you run it.

-- COMMAND ----------

-- Bronze copy of stores.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.stores
COMMENT 'Raw copy of stores.csv. One row per store. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/stores.csv',
  format => 'csv',
  header => true,
  schema => '
    store_id STRING,
    store_name STRING,
    country STRING,
    city STRING,
    store_format STRING,
    open_date STRING,
    floor_area_sqm STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- Bronze copy of customers.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.customers
COMMENT 'Raw copy of customers.csv. One row per customer. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/customers.csv',
  format => 'csv',
  header => true,
  schema => '
    customer_id STRING,
    first_name STRING,
    last_name STRING,
    email STRING,
    phone STRING,
    birth_date STRING,
    country STRING,
    city STRING,
    signup_date STRING,
    loyalty_tier STRING,
    signup_channel STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- Bronze copy of products.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.products
COMMENT 'Raw copy of products.csv. One row per product. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/products.csv',
  format => 'csv',
  header => true,
  schema => '
    product_id STRING,
    sku STRING,
    product_name STRING,
    category STRING,
    subcategory STRING,
    brand STRING,
    supplier STRING,
    pack_size STRING,
    unit_cost STRING,
    unit_price STRING,
    is_perishable STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- MAGIC %md
-- MAGIC ## 4B. Your turn: the other four tables
-- MAGIC The pattern is exactly the same. Only the file name and the column list change. Run each cell and wait for it to finish before the next one.
-- MAGIC `order_items` is the biggest file, so give it a little more time.

-- COMMAND ----------

-- Bronze copy of orders.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.orders
COMMENT 'Raw copy of orders.csv. One row per order. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/orders.csv',
  format => 'csv',
  header => true,
  schema => '
    order_id STRING,
    customer_id STRING,
    store_id STRING,
    order_timestamp STRING,
    channel STRING,
    fulfilment_type STRING,
    order_status STRING,
    delivery_fee STRING,
    order_total STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- Bronze copy of order_items.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.order_items
COMMENT 'Raw copy of order_items.csv. One row per order line. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/order_items.csv',
  format => 'csv',
  header => true,
  schema => '
    order_item_id STRING,
    order_id STRING,
    product_id STRING,
    quantity STRING,
    unit_price STRING,
    discount_amount STRING,
    line_total STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- Bronze copy of payments.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.payments
COMMENT 'Raw copy of payments.csv. One row per payment. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/payments.csv',
  format => 'csv',
  header => true,
  schema => '
    payment_id STRING,
    order_id STRING,
    payment_method STRING,
    payment_date STRING,
    amount STRING,
    payment_status STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- Bronze copy of returns.csv. Every column stays text, exactly as it arrived.
CREATE OR REPLACE TABLE freshroots_catalog.bronze.`returns`
COMMENT 'Raw copy of returns.csv. One row per return. All text, nothing cleaned.'
AS
SELECT
  *,                                                -- the original columns, untouched
  current_timestamp()              AS _ingested_at,           -- when it was loaded
  _metadata.file_path              AS _source_file,           -- file it came from
  _metadata.file_modification_time AS _source_file_modified_at, -- file last changed
  current_batch                    AS _batch_id               -- run that loaded it
FROM read_files(
  '/Volumes/freshroots_catalog/landing/raw_files/returns.csv',
  format => 'csv',
  header => true,
  schema => '
    return_id STRING,
    order_item_id STRING,
    order_id STRING,
    return_date STRING,
    return_reason STRING,
    return_quantity STRING,
    refund_amount STRING,
    return_status STRING',
  rescuedDataColumn => '_rescued_data'   -- misfits are kept here instead of being lost
);

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 5: Check your Bronze layer
-- MAGIC A load is not finished until you have proved it. Two checks: do the row counts match the files, and did anything get rescued?

-- COMMAND ----------

-- Step 5.1  Compare the rows we loaded with the rows we expected from each file.
-- Every line should say PASS.
WITH actual AS (
  SELECT 'stores' AS table_name, COUNT(*) AS actual_rows
  FROM freshroots_catalog.bronze.stores
  UNION ALL
  SELECT 'customers', COUNT(*)
  FROM freshroots_catalog.bronze.customers
  UNION ALL
  SELECT 'products', COUNT(*)
  FROM freshroots_catalog.bronze.products
  UNION ALL
  SELECT 'orders', COUNT(*)
  FROM freshroots_catalog.bronze.orders
  UNION ALL
  SELECT 'order_items', COUNT(*)
  FROM freshroots_catalog.bronze.order_items
  UNION ALL
  SELECT 'payments', COUNT(*)
  FROM freshroots_catalog.bronze.payments
  UNION ALL
  SELECT 'returns', COUNT(*)
  FROM freshroots_catalog.bronze.`returns`
),
expected AS (
  SELECT * FROM VALUES
    ('stores', 20),
    ('customers', 151500),
    ('products', 3015),
    ('orders', 816400),
    ('order_items', 2440413),
    ('payments', 817243),
    ('returns', 61653)
  AS e(table_name, expected_rows)
)
SELECT
  a.table_name,
  e.expected_rows,
  a.actual_rows,
  IF(a.actual_rows = e.expected_rows, 'PASS', 'CHECK') AS result
FROM actual a
JOIN expected e ON a.table_name = e.table_name
ORDER BY a.actual_rows;

-- COMMAND ----------

-- Step 5.2  Did any row fail to fit its schema? Every number here should be 0.
SELECT 'stores' AS table_name, COUNT(*) AS rescued_rows
FROM freshroots_catalog.bronze.stores WHERE _rescued_data IS NOT NULL
UNION ALL
SELECT 'customers', COUNT(*)
FROM freshroots_catalog.bronze.customers WHERE _rescued_data IS NOT NULL
UNION ALL
SELECT 'products', COUNT(*)
FROM freshroots_catalog.bronze.products WHERE _rescued_data IS NOT NULL
UNION ALL
SELECT 'orders', COUNT(*)
FROM freshroots_catalog.bronze.orders WHERE _rescued_data IS NOT NULL
UNION ALL
SELECT 'order_items', COUNT(*)
FROM freshroots_catalog.bronze.order_items WHERE _rescued_data IS NOT NULL
UNION ALL
SELECT 'payments', COUNT(*)
FROM freshroots_catalog.bronze.payments WHERE _rescued_data IS NOT NULL
UNION ALL
SELECT 'returns', COUNT(*)
FROM freshroots_catalog.bronze.`returns` WHERE _rescued_data IS NOT NULL;

-- COMMAND ----------

-- Step 5.3  The table passport: columns, types, comment and storage details.
-- Notice that every raw column is STRING.
DESCRIBE TABLE EXTENDED freshroots_catalog.bronze.orders;

-- COMMAND ----------

-- Step 5.4  Scroll right to see the four ingestion metadata columns we added.
SELECT * FROM freshroots_catalog.bronze.orders LIMIT 10;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 6: A reusable quality profile
-- MAGIC A profile is a health check. It does not change any data. It measures it, so we know what we are dealing with before we clean.
-- MAGIC
-- MAGIC We build the profile once, and it works on every Bronze table, today and in the future:
-- MAGIC - **Table level:** how many rows, how many distinct keys, how many exact duplicate rows
-- MAGIC - **Column level:** how many empty values, how many blanks, how many distinct values
-- MAGIC
-- MAGIC First we create the three small tables that hold the results.

-- COMMAND ----------

-- Step 6.1  Tell the profile which column is the key (the unique ID) of each table.
CREATE OR REPLACE TABLE freshroots_catalog.ops.table_keys
COMMENT 'The key column of each Bronze table. The quality profile reads this list.'
AS
SELECT * FROM VALUES
  ('stores', 'store_id'),
  ('customers', 'customer_id'),
  ('products', 'product_id'),
  ('orders', 'order_id'),
  ('order_items', 'order_item_id'),
  ('payments', 'payment_id'),
  ('returns', 'return_id')
AS t(table_name, key_column);

-- Step 6.2  A results table for the table-level profile.
CREATE TABLE IF NOT EXISTS freshroots_catalog.ops.bronze_table_profile (
  profiled_at   TIMESTAMP,
  batch_id      STRING,
  table_name    STRING,
  key_column    STRING,
  total_rows    BIGINT,
  distinct_keys BIGINT,
  null_keys     BIGINT,
  distinct_rows BIGINT
)
COMMENT 'Table-level quality profile of the Bronze layer, one row per table per batch';

-- Step 6.3  A results table for the column-level profile.
CREATE TABLE IF NOT EXISTS freshroots_catalog.ops.bronze_column_profile (
  profiled_at    TIMESTAMP,
  batch_id       STRING,
  table_name     STRING,
  column_name    STRING,
  total_rows     BIGINT,
  null_count     BIGINT,
  blank_count    BIGINT,
  distinct_count BIGINT
)
COMMENT 'Column-level quality profile of the Bronze layer, one row per column per batch';

-- COMMAND ----------

-- DBTITLE 1,Cell 31
-- Step 6.3  BATCH LABEL
-- This creates one label for the whole run. Cells 6.4 and 6.5 both read it,
-- so their results carry the same batch id and can be joined later.
-- Run this cell again only when you want to start a brand new batch.
DECLARE OR REPLACE VARIABLE current_batch STRING DEFAULT date_format(current_timestamp(), 'yyyyMMdd_HHmmss');

SELECT current_batch;

-- COMMAND ----------

-- DBTITLE 1,Cell 32
-- Step 6.5  COLUMN-LEVEL PROFILE
-- This loop visits every Bronze column and measures it.
-- It skips our own metadata columns (they start with an underscore).
-- It can take a few minutes because it reads every column of every table.
BEGIN
  DECLARE stmt STRING;

  -- Clear any earlier profile for this batch so we can re-run safely
  DELETE FROM freshroots_catalog.ops.bronze_column_profile
  WHERE batch_id = current_batch;

  -- NOTE: no brackets around the query after AS
  FOR c AS
    SELECT table_name, column_name
    FROM freshroots_catalog.information_schema.columns
    WHERE table_schema = 'bronze'
      AND left(column_name, 1) <> '_'
      -- Skip complex columns, because DISTINCT cannot count them
      AND data_type NOT IN ('ARRAY', 'MAP', 'STRUCT')
  DO
    -- Build the measuring query for this one column.
    -- Order of values: total rows, null count, blank count, distinct count
    SET stmt = concat(
      'INSERT INTO freshroots_catalog.ops.bronze_column_profile ',
      'SELECT current_timestamp(), :batch_id, :table_name, :column_name, ',
      'COUNT(*), ',
      'COUNT_IF(`', c.column_name, '` IS NULL), ',
      'COUNT_IF(trim(CAST(`', c.column_name, '` AS STRING)) = :blank), ',
      'COUNT(DISTINCT `', c.column_name, '`) ',
      'FROM freshroots_catalog.bronze.`', c.table_name, '`'
    );

    -- Run it, passing in the batch, table, and column names
    EXECUTE IMMEDIATE stmt
      USING current_batch AS batch_id,
            c.table_name AS table_name,
            c.column_name AS column_name,
            '' AS blank;
  END FOR;
END;

-- COMMAND ----------

-- Step 6.5  COLUMN-LEVEL PROFILE
-- This loop visits every Bronze column and measures it.
-- It skips our own metadata columns (they start with an underscore).
-- It can take a few minutes because it reads every column of every table.
BEGIN
  -- Variables must be declared first, before any other statement in the block.
  DECLARE stmt STRING;

  -- The batch label stamps every row we write, so each run can be told apart.
  -- If your earlier cells already create a batch id, replace this line
  -- with that same value so the profile matches the rest of your pipeline.
  DECLARE current_batch STRING DEFAULT date_format(current_timestamp(), 'yyyyMMdd_HHmmss');

  -- Clear any earlier profile for this batch so we can re-run safely
  DELETE FROM freshroots_catalog.ops.bronze_column_profile
  WHERE batch_id = current_batch;

  FOR c AS
    SELECT table_name, column_name
    FROM freshroots_catalog.information_schema.columns
    WHERE table_schema = 'bronze'
      AND left(column_name, 1) <> '_'
      AND data_type NOT IN ('ARRAY', 'MAP', 'STRUCT')
  DO
    -- Build the measuring query for this one column.
    -- Order of values: total rows, null count, blank count, distinct count
    SET stmt = concat(
      'INSERT INTO freshroots_catalog.ops.bronze_column_profile ',
      'SELECT current_timestamp(), :batch_id, :table_name, :column_name, ',
      'COUNT(*), ',
      'COUNT_IF(`', c.column_name, '` IS NULL), ',
      'COUNT_IF(trim(CAST(`', c.column_name, '` AS STRING)) = :blank), ',
      'COUNT(DISTINCT `', c.column_name, '`) ',
      'FROM freshroots_catalog.bronze.`', c.table_name, '`'
    );

    -- Run it, passing in the batch, table, and column names
    EXECUTE IMMEDIATE stmt
      USING current_batch AS batch_id,
            c.table_name AS table_name,
            c.column_name AS column_name,
            '' AS blank;
  END FOR;
END;

-- COMMAND ----------

-- Step 6.7  Read the column-level profile: only columns that contain empty values.
SELECT
  table_name,
  column_name,
  total_rows,
  null_count,
  blank_count,
  distinct_count,
  round(100.0 * null_count / total_rows, 2) AS null_pct
FROM freshroots_catalog.ops.bronze_column_profile
WHERE batch_id = current_batch
  AND null_count > 0
ORDER BY null_pct DESC;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Part 7: Your turn, think like an analyst
-- MAGIC You have a profile. Now use it to ask questions of the raw data. Each starter cell below runs as it is. Change it to answer the question.
-- MAGIC Do not clean anything yet. Cleaning is Session 2. Today we only discover.

-- COMMAND ----------

-- Exercise 1.  Which values does the channel column hold, and how many rows has each?
-- Hint: group by channel and count. Which values mean the same thing?
SELECT * FROM freshroots_catalog.bronze.orders LIMIT 5;   -- replace with your query

-- COMMAND ----------

-- Exercise 2.  How many order lines have a unit_price starting with a dollar sign?
-- Hint: use a WHERE clause with LIKE '$%'
SELECT * FROM freshroots_catalog.bronze.order_items LIMIT 5;   -- replace with your query

-- COMMAND ----------

-- Exercise 3.  How many customers have no country?
-- Hint: a missing value is NULL. Use IS NULL.
SELECT * FROM freshroots_catalog.bronze.customers LIMIT 5;   -- replace with your query

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Wrap-up
-- MAGIC You now have a governed lakehouse structure, seven Bronze tables with a full paper trail, and a reusable quality profile.
-- MAGIC
-- MAGIC **Checklist before you leave**
-- MAGIC - Catalog, five schemas and one volume exist
-- MAGIC - All 7 Bronze tables show PASS on the row count check
-- MAGIC - No rescued rows
-- MAGIC - The profile found duplicates and empty values. Write down which tables have them.
-- MAGIC
-- MAGIC **Next session:** we clean it. Types, keys, dates, duplicates, nulls, a quarantine table for bad records, then the Gold star schema.

-- COMMAND ----------

-- OPTIONAL RESET. Only use this if you want to start Bronze again from nothing.
-- To use it, delete the two dashes at the start of the line below, then run the cell.
-- DROP SCHEMA IF EXISTS freshroots_catalog.bronze CASCADE;
SELECT 'Reset is switched off. Nothing was changed.' AS note;