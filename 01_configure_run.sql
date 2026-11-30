-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 01 Configure the run
-- MAGIC **Job task 1.** This task turns the dials. It reads the job parameters and saves them in one place, the table
-- MAGIC `ops.pipeline_config`. Every later task reads its settings from that table.
-- MAGIC
-- MAGIC | Parameter | What it does | Default |
-- MAGIC |---|---|---|
-- MAGIC | `batch_id` | A name for this run. The job fills it automatically | manual_run |
-- MAGIC | `period_start` | First day of the data window | 2023-01-01 |
-- MAGIC | `period_end` | Last day of the data window | 2025-12-31 |
-- MAGIC | `fail_on_check` | true stops the job if a quality check fails | true |

-- COMMAND ----------

-- Work inside our catalog.
USE CATALOG freshroots_catalog;

-- COMMAND ----------

-- The dials. A widget is a named setting. A Lakeflow Job fills these from its job parameters.
CREATE WIDGET TEXT batch_id DEFAULT 'manual_run';
CREATE WIDGET TEXT period_start DEFAULT '2023-01-01';
CREATE WIDGET TEXT period_end DEFAULT '2025-12-31';
CREATE WIDGET TEXT fail_on_check DEFAULT 'true';

-- COMMAND ----------

-- Save the dials in one row. Later tasks read this row, so every task agrees on the settings.
DELETE FROM ops.pipeline_config;

INSERT INTO ops.pipeline_config
VALUES (:batch_id, CAST(:period_start AS DATE), CAST(:period_end AS DATE),
        lower(:fail_on_check), current_timestamp());

-- COMMAND ----------

-- Refuse to continue on nonsense settings. If a condition is false, the task fails here.
SELECT
  assert_true(period_start <= period_end, 'period_start is after period_end') AS dates_ok,
  assert_true(fail_on_check IN ('true', 'false'), 'fail_on_check must be true or false') AS gate_ok
FROM ops.pipeline_config;

-- COMMAND ----------

-- Tell the run log this task succeeded, and show the settings of this run.
INSERT INTO ops.pipeline_run_log
SELECT batch_id, 'configure', 'SUCCEEDED',
       concat('window ', CAST(period_start AS STRING), ' to ', CAST(period_end AS STRING),
              ', gate ', fail_on_check),
       current_timestamp()
FROM ops.pipeline_config;

SELECT * FROM ops.pipeline_config;
