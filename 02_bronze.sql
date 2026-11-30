-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 02 Bronze
-- MAGIC **Job task 2.** Loads the seven raw files from the volume into Bronze tables, exactly as in Week 4 Session 1.
-- MAGIC Every column stays text, and every row carries its paper trail.

-- COMMAND ----------

-- Work inside our catalog, and read this run's batch id from the run settings.
USE CATALOG freshroots_catalog;

DECLARE OR REPLACE VARIABLE current_batch STRING;
SET VAR current_batch = (SELECT batch_id FROM ops.pipeline_config);

-- COMMAND ----------

-- Write the first line of this task's story in the run log.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'bronze', 'STARTED', CAST(NULL AS STRING), current_timestamp();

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

-- Tell the run log this task succeeded.
INSERT INTO ops.pipeline_run_log
SELECT current_batch, 'bronze', 'SUCCEEDED',
       concat('orders ', CAST((SELECT count(*) FROM bronze.orders) AS STRING),
              ', order_items ', CAST((SELECT count(*) FROM bronze.order_items) AS STRING)),
       current_timestamp();
