-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 07 Run the agent
-- MAGIC This notebook is the agent. It answers every question that is waiting in `agent.question_queue` with status `PENDING`.
-- MAGIC
-- MAGIC Run it from top to bottom with **Run all**. A full run of the twenty-five prepared questions takes longer than the earlier version,
-- MAGIC because the tools read millions of rows and the brain is called for every step of every question. Expect around ten to twenty minutes.
-- MAGIC
-- MAGIC **The seven stages.** Read them in order. Each stage is one cell, and each one leaves its result in a table you can open afterwards.
-- MAGIC
-- MAGIC | Stage | What happens | Who does it | Guardrail |
-- MAGIC |---|---|---|---|
-- MAGIC | 1 Screen | The question is checked for injection, deletes, personal data and raw-table requests | Text patterns | INPUT |
-- MAGIC | 2 Gate | The `data_health` tool runs first. If any table is not balanced, the agent stops | A tool | GATE |
-- MAGIC | 3 Plan | The brain chooses the next step: one approved tool, or finish. The plan is then checked line by line | Brain, then code | PLAN |
-- MAGIC | 4 Act | The chosen tool runs, or a checked query runs. The rows are saved as evidence. Stages 3 and 4 repeat, up to three steps, so the agent can follow up on what it found | A tool | TOOL |
-- MAGIC | 5 Write | The brain writes a short answer using only the evidence from every step | Brain | |
-- MAGIC | 6 Verify | Every number in the answer must be found in the evidence | Code | OUTPUT |
-- MAGIC | 7 Record | The final outcome is saved. Recommendations wait for a person to approve them | Code | Human approval |
-- MAGIC
-- MAGIC The brain only ever does two jobs: choose the next step, and write words. It never touches the data, and everything it says is checked by code.
-- MAGIC
-- MAGIC **What makes it work like an analyst.** It can investigate a change with `investigate_change`, follow up on what it finds, and answer a question nobody planned for with a checked query in `ask_data`.
-- MAGIC **What keeps it trustworthy.** Every plan is checked before anything runs, every query is read-only and limited to approved Gold tables, and every number in the answer must come from the evidence.

-- COMMAND ----------

-- Work inside our catalog.
USE CATALOG freshroots_catalog;

-- COMMAND ----------

-- Step 0.1  Name this run, and read the data window from the data itself. No date is typed anywhere.
-- Every row the agent writes carries this run id.
DECLARE OR REPLACE VARIABLE agent_run STRING;
SET VAR agent_run = concat('agent_', date_format(current_timestamp(), 'yyyyMMdd_HHmmss'));

DECLARE OR REPLACE VARIABLE v_data_start DATE;
DECLARE OR REPLACE VARIABLE v_data_end DATE;
SET VAR v_data_start = (SELECT data_start FROM ops.vw_data_window);
SET VAR v_data_end = (SELECT data_end FROM ops.vw_data_window);

SELECT agent_run AS this_run_id, v_data_start AS data_starts, v_data_end AS data_ends;

-- COMMAND ----------

-- Step 0.2  Take a snapshot of the questions to answer in this run.
CREATE OR REPLACE TABLE agent.current_questions
COMMENT 'The questions being answered in the current run. Rebuilt at the start of every run'
AS
SELECT agent_run AS run_id, question_id, trim(question_text) AS question_text
FROM agent.question_queue
WHERE status = 'PENDING';

SELECT count(*) AS questions_to_answer FROM agent.current_questions;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Stage 1: Screen the question
-- MAGIC Before the brain sees anything, plain text patterns catch the obvious abuses. The rules live in `agent.guardrail_rules`.
-- MAGIC If several rules match, the one with the lowest priority number wins, the same way the first rule wins in the Silver `CASE` blocks.

-- COMMAND ----------

INSERT INTO agent.screen_results
WITH hits AS (
  SELECT q.question_id, r.reason_code,
         row_number() OVER (PARTITION BY q.question_id ORDER BY r.priority) AS rn
  FROM agent.current_questions q
  JOIN agent.guardrail_rules r
    ON r.stage = 'INPUT' AND lower(q.question_text) RLIKE r.pattern
)
SELECT q.run_id, q.question_id, h.reason_code IS NULL AS passed, h.reason_code
FROM agent.current_questions q
LEFT JOIN hits h ON h.question_id = q.question_id AND h.rn = 1;

SELECT passed, count(*) AS questions FROM agent.screen_results WHERE run_id = agent_run GROUP BY passed;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Stage 2: The data health gate
-- MAGIC The agent never trusts a number before it has checked the data. The `data_health` tool runs **first**, once per run.
-- MAGIC If any table says CHECK, every question is blocked. A wrong answer delivered confidently is worse than no answer.

-- COMMAND ----------

DECLARE OR REPLACE VARIABLE data_ok BOOLEAN;
SET VAR data_ok = (SELECT count_if(status <> 'BALANCED') = 0 FROM freshroots_catalog.tools.data_health());

-- Log the gate in the tool-call trace. Step 0 belongs to the whole run, not to one question.
INSERT INTO agent.tool_calls
SELECT agent_run, '(gate)', 0, 'data_health', '{}', count(*),
       to_json(collect_list(struct(*))), current_timestamp()
FROM freshroots_catalog.tools.data_health();

SELECT data_ok AS data_is_healthy;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Stages 3 and 4: Plan, check the plan, act, and repeat
-- MAGIC **Plan.** We fill the blanks in the planner instructions with live facts: the approved tool list from the registry, the real country, category and store names, the layout of the Gold tables, and the data window.
-- MAGIC The brain replies with a small JSON plan.
-- MAGIC
-- MAGIC **Check the plan.** We never trust the brain. The code reads the plan and applies rules, in order. The first rule that matches rejects the plan. A rejected plan means **nothing runs**.
-- MAGIC
-- MAGIC **Act, then look again.** The chosen tool runs and its rows are saved as evidence. If the first step returned rows, the brain is shown that evidence and chooses a **second step**, or says it is finished. A third step is allowed.
-- MAGIC This is how an analyst works: look, think, look again. If a follow-up plan is rejected, the agent simply stops investigating and answers from the evidence it already has.

-- COMMAND ----------

-- Step 3.1  Fill the blanks in the planner instructions. Only the history and the question are left for later.
DECLARE OR REPLACE VARIABLE v_tools STRING;
DECLARE OR REPLACE VARIABLE v_countries STRING;
DECLARE OR REPLACE VARIABLE v_categories STRING;
DECLARE OR REPLACE VARIABLE v_stores STRING;
DECLARE OR REPLACE VARIABLE v_schema STRING;
DECLARE OR REPLACE VARIABLE v_planner STRING;
DECLARE OR REPLACE VARIABLE v_approved ARRAY<STRING>;
DECLARE OR REPLACE VARIABLE v_gold_allowed ARRAY<STRING>;
DECLARE OR REPLACE VARIABLE v_max_steps INT;

-- The most steps the agent may take for one question.
SET VAR v_max_steps = 3;

-- The approved list: a tool that is not in the registry is not allowed.
SET VAR v_approved = (SELECT collect_list(tool_name) FROM freshroots_catalog.tools.tool_registry);

SET VAR v_tools = (
  SELECT concat_ws(chr(10), collect_list(concat('- ', tool_name, ': ', purpose, ' | inputs: ', inputs)))
  FROM freshroots_catalog.tools.tool_registry);
SET VAR v_countries = (
  SELECT concat_ws(', ', array_sort(collect_set(country))) FROM freshroots_catalog.gold.dim_store);
SET VAR v_categories = (
  SELECT concat_ws(', ', array_sort(collect_set(category))) FROM freshroots_catalog.gold.dim_product);
SET VAR v_stores = (
  SELECT concat_ws(', ', array_sort(collect_set(store_name))) FROM freshroots_catalog.gold.dim_store);

-- The only tables ask_data may read. Sales and refunds come only through the two rule views.
SET VAR v_gold_allowed = array(
  'gold.vw_sales_lines', 'gold.vw_refunds_approved', 'gold.dim_date', 'gold.dim_store',
  'gold.dim_customer', 'gold.dim_product', 'gold.dim_order_profile',
  'freshroots_catalog.gold.vw_sales_lines', 'freshroots_catalog.gold.vw_refunds_approved',
  'freshroots_catalog.gold.dim_date', 'freshroots_catalog.gold.dim_store',
  'freshroots_catalog.gold.dim_customer', 'freshroots_catalog.gold.dim_product',
  'freshroots_catalog.gold.dim_order_profile');

-- The layout of those tables, read from the catalog, so the planner knows the real column names.
SET VAR v_schema = (
  SELECT concat_ws(chr(10), collect_list(line))
  FROM (
    SELECT concat('gold.', table_name, ' (',
                  concat_ws(', ', transform(
                    sort_array(collect_list(named_struct('pos', ordinal_position,
                                                         'txt', concat(column_name, ' ', data_type)))),
                    x -> x.txt)),
                  ')') AS line
    FROM freshroots_catalog.information_schema.columns
    WHERE table_schema = 'gold'
      AND table_name IN ('vw_sales_lines', 'vw_refunds_approved', 'dim_date', 'dim_store',
                         'dim_customer', 'dim_product', 'dim_order_profile')
    GROUP BY table_name));

SET VAR v_planner = replace(replace(replace(replace(replace(replace(replace(replace(
  (SELECT text FROM agent.instructions WHERE instruction_id = 'planner_role' ORDER BY version DESC LIMIT 1),
  '<<tools>>', v_tools),
  '<<data_start>>', CAST(v_data_start AS STRING)),
  '<<data_end>>', CAST(v_data_end AS STRING)),
  '<<countries>>', v_countries),
  '<<categories>>', v_categories),
  '<<stores>>', v_stores),
  '<<schema>>', v_schema),
  '<<max_steps>>', CAST(v_max_steps AS STRING));

-- Show the planner instructions exactly as the brain will see them (history and question are still blanks).
SELECT v_planner AS planner_instructions;

-- COMMAND ----------

-- Step 3.2  The names the plan is allowed to use. Used to fix upper and lower case and to catch unknown names.
CREATE OR REPLACE TEMP VIEW known_names AS
SELECT 'country' AS dimension, country AS name FROM freshroots_catalog.gold.dim_store GROUP BY country
UNION ALL
SELECT 'category', category FROM freshroots_catalog.gold.dim_product GROUP BY category
UNION ALL
SELECT 'store', store_name FROM freshroots_catalog.gold.dim_store GROUP BY store_name;

-- COMMAND ----------

-- Step 3.3  The investigation loop. One pass of the loop is one step.
-- (a) Ask the brain for the next step. From step 2 on, it is shown the evidence so far.
-- (b) Read the plan, check it, and save it. The FIRST rule that matches wins. NULL means the plan is valid.
-- (c) Run the chosen tool, or the checked query, and save the rows as evidence.
-- Inputs that the chosen tool does not use are set to NULL, so a plan holds only what the tool will receive.
BEGIN
  DECLARE round_no INT DEFAULT 1;

  WHILE round_no <= v_max_steps DO

    -- (a) Ask the brain. Only questions that passed the screen, only if the data is healthy,
    --     and from step 2 on only questions whose last step was valid and returned rows.
    CREATE OR REPLACE TABLE agent.stage_plan_raw
    COMMENT 'Raw planner replies for the current step of the current run'
    AS
    WITH hist AS (
      SELECT question_id,
             concat_ws(chr(10), transform(
               sort_array(collect_list(named_struct('step', step,
                 'txt', concat('STEP ', CAST(step AS STRING), ' | tool: ', tool_name,
                               ' | inputs: ', inputs_json, ' | rows: ', CAST(rows_returned AS STRING),
                               chr(10), substr(output_json, 1, 20000))))),
               x -> x.txt)) AS history
      FROM agent.tool_calls
      WHERE run_id = agent_run AND step >= 1
      GROUP BY question_id
    ),
    active AS (
      SELECT p.question_id
      FROM agent.plans p
      JOIN agent.tool_calls t
        ON t.run_id = p.run_id AND t.question_id = p.question_id AND t.step = p.step
      WHERE p.run_id = agent_run AND p.step = round_no - 1
        AND p.plan_status = 'VALID' AND t.rows_returned > 0
    )
    SELECT q.run_id, q.question_id, round_no AS step,
           agent.ask_llm(
             replace(replace(v_planner,
               '<<history>>', coalesce(h.history, 'Nothing yet. This is the first step.')),
               '<<question>>', q.question_text)) AS raw_response
    FROM agent.current_questions q
    JOIN agent.screen_results s ON s.run_id = q.run_id AND s.question_id = q.question_id
    LEFT JOIN hist h ON h.question_id = q.question_id
    WHERE s.passed AND data_ok
      AND (round_no = 1 OR q.question_id IN (SELECT question_id FROM active));

    -- (b) Read each plan, check it, and save it.
    INSERT INTO agent.plans
    WITH j AS (
      SELECT run_id, question_id, step, raw_response,
             regexp_extract(coalesce(raw_response, ''), '(?s)([{].*[}])', 1) AS plan_json
      FROM agent.stage_plan_raw
    ),
    p AS (
      SELECT j.*,
             from_json(plan_json,
               'tool STRING, p_start STRING, p_end STRING, p_country STRING, p_category STRING, p_dimension STRING, p_base_start STRING, p_base_end STRING, p_group_a STRING, p_group_b STRING, p_sql STRING, reason STRING') AS x
      FROM j
    ),
    c AS (
      SELECT run_id, question_id, step, raw_response, plan_json, x.reason AS planner_reason,
             x.tool IS NULL AS not_json,
             lower(trim(x.tool)) AS tool,
             CASE WHEN lower(trim(x.p_start)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_start) END AS s_raw,
             CASE WHEN lower(trim(x.p_end)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_end) END AS e_raw,
             CASE WHEN lower(trim(x.p_base_start)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_base_start) END AS bs_raw,
             CASE WHEN lower(trim(x.p_base_end)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_base_end) END AS be_raw,
             CASE WHEN lower(trim(x.p_country)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_country) END AS country_raw,
             CASE WHEN lower(trim(x.p_category)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_category) END AS category_raw,
             CASE WHEN lower(trim(x.p_dimension)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE lower(trim(x.p_dimension)) END AS dim,
             CASE WHEN lower(trim(x.p_group_a)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_group_a) END AS ga_raw,
             CASE WHEN lower(trim(x.p_group_b)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_group_b) END AS gb_raw,
             CASE WHEN lower(trim(x.p_sql)) IN ('', 'null', 'none', 'n/a') THEN NULL ELSE trim(x.p_sql) END AS sql_raw
      FROM p
    ),
    d AS (
      SELECT c.*,
             try_cast(s_raw AS DATE) AS p_start,
             try_cast(e_raw AS DATE) AS p_end,
             try_cast(bs_raw AS DATE) AS base_start,
             try_cast(be_raw AS DATE) AS base_end,
             tool IN ('kpi_summary', 'sales_trend', 'period_variance', 'return_risk', 'compare_groups', 'investigate_change') AS needs_dates,
             tool IN ('period_variance', 'investigate_change') AS needs_base,
             -- the query text with line breaks flattened, so the checks below can read it
             translate(lower(coalesce(sql_raw, '')), concat(chr(10), chr(13), chr(9)), '   ') AS sq
      FROM c
    ),
    v AS (
      SELECT d.*,
             kc.name AS country_canon, kg.name AS category_canon,
             ga.name AS ga_canon, gb.name AS gb_canon,
             regexp_extract_all(sq, '(from|join)[ ]+([a-z_][a-z0-9_.]*)', 2) AS from_ids,
             regexp_extract_all(sq, '(^|[ ,(])([a-z_][a-z0-9_]*)[ ]+as[ ]*[(]', 2) AS cte_ids
      FROM d
      LEFT JOIN known_names kc ON kc.dimension = 'country' AND lower(kc.name) = lower(d.country_raw)
      LEFT JOIN known_names kg ON kg.dimension = 'category' AND lower(kg.name) = lower(d.category_raw)
      LEFT JOIN known_names ga ON ga.dimension = d.dim AND lower(ga.name) = lower(d.ga_raw)
      LEFT JOIN known_names gb ON gb.dimension = d.dim AND lower(gb.name) = lower(d.gb_raw)
    ),
    checked AS (
      SELECT v.*,
             CASE
               WHEN not_json THEN 'PLAN_NOT_JSON'
               WHEN tool IN ('none', 'finish') AND step = 1 THEN 'NO_APPROVED_TOOL'
               WHEN tool IN ('none', 'finish') THEN CAST(NULL AS STRING)
               WHEN NOT array_contains(v_approved, tool) THEN 'TOOL_NOT_APPROVED'
               WHEN needs_dates AND (s_raw IS NULL OR e_raw IS NULL) THEN 'MISSING_INPUT'
               WHEN needs_dates AND (p_start IS NULL OR p_end IS NULL) THEN 'BAD_DATE'
               WHEN needs_base AND (bs_raw IS NULL OR be_raw IS NULL) THEN 'MISSING_INPUT'
               WHEN needs_base AND (base_start IS NULL OR base_end IS NULL) THEN 'BAD_DATE'
               WHEN needs_dates AND (p_start < v_data_start OR p_end > v_data_end) THEN 'DATE_OUT_OF_RANGE'
               WHEN needs_base AND (base_start < v_data_start OR base_end > v_data_end) THEN 'DATE_OUT_OF_RANGE'
               WHEN needs_dates AND p_start > p_end THEN 'START_AFTER_END'
               WHEN needs_base AND base_start > base_end THEN 'START_AFTER_END'
               WHEN tool IN ('period_variance', 'return_risk', 'compare_groups')
                    AND (dim IS NULL OR dim NOT IN ('country', 'category', 'store')) THEN 'BAD_DIMENSION'
               WHEN tool IN ('kpi_summary', 'sales_trend', 'return_risk', 'investigate_change')
                    AND country_raw IS NOT NULL AND country_canon IS NULL THEN 'UNKNOWN_COUNTRY'
               WHEN tool IN ('sales_trend', 'investigate_change')
                    AND category_raw IS NOT NULL AND category_canon IS NULL THEN 'UNKNOWN_CATEGORY'
               WHEN tool = 'compare_groups' AND (ga_raw IS NULL OR gb_raw IS NULL) THEN 'MISSING_INPUT'
               WHEN tool = 'compare_groups' AND (ga_canon IS NULL OR gb_canon IS NULL) THEN 'UNKNOWN_GROUP'
               -- ask_data: the brain wrote a query, so the code reads it before anything runs.
               WHEN tool = 'ask_data' AND sql_raw IS NULL THEN 'MISSING_INPUT'
               WHEN tool = 'ask_data' AND (
                      NOT (sq RLIKE '^[ ]*(select|with)[ (]')
                      OR sq RLIKE '[;`]|--|/[*]'
                      OR sq RLIKE '(^|[^a-z0-9_])(insert|update|delete|drop|create|alter|grant|revoke|merge|truncate|call|copy|set|use|execute|optimize|vacuum|refresh|describe|show|explain|load|into|ai_[a-z_]+|http_request|read_files|bronze|silver|landing|ops|tools|agent|information_schema|system|email|phone|birth_date|full_name|first_name|last_name|address)([^a-z0-9_]|$)'
                    ) THEN 'SQL_NOT_SAFE'
               WHEN tool = 'ask_data' AND (
                      size(from_ids) = 0
                      OR size(array_except(array_except(from_ids, v_gold_allowed), cte_ids)) > 0
                      OR sq RLIKE '(from|join)[ ]+[a-z_][a-z0-9_.]*([ ]+(as[ ]+)?[a-z_][a-z0-9_]*)?[ ]*,'
                    ) THEN 'SQL_BAD_TABLE'
             END AS reject_reason
      FROM v
    )
    SELECT run_id, question_id, step, raw_response, plan_json, tool,
           CASE WHEN needs_dates THEN p_start END AS p_start,
           CASE WHEN needs_dates THEN p_end END AS p_end,
           CASE WHEN tool IN ('kpi_summary', 'sales_trend', 'return_risk', 'investigate_change') THEN country_canon END AS p_country,
           CASE WHEN tool IN ('sales_trend', 'investigate_change') THEN category_canon END AS p_category,
           CASE WHEN tool IN ('period_variance', 'return_risk', 'compare_groups') THEN dim END AS p_dimension,
           CASE WHEN needs_base THEN base_start END AS p_base_start,
           CASE WHEN needs_base THEN base_end END AS p_base_end,
           CASE WHEN tool = 'compare_groups' THEN ga_canon END AS p_group_a,
           CASE WHEN tool = 'compare_groups' THEN gb_canon END AS p_group_b,
           CASE WHEN tool = 'ask_data' THEN sql_raw END AS p_sql,
           planner_reason,
           CASE WHEN reject_reason IS NOT NULL THEN 'REJECTED'
                WHEN tool IN ('none', 'finish') THEN 'FINISHED'
                ELSE 'VALID' END AS plan_status,
           reject_reason,
           current_timestamp() AS planned_at
    FROM checked;

    -- (c) Run every valid plan of this step. One tool call per plan. Each call is saved in the trace.
    FOR c AS
      SELECT run_id, question_id, step, tool, p_start, p_end, p_country, p_category, p_dimension,
             p_base_start, p_base_end, p_group_a, p_group_b, p_sql
      FROM agent.plans
      WHERE run_id = agent_run AND step = round_no AND plan_status = 'VALID'
      ORDER BY question_id
    DO
      -- Each call has its own small block. If one query fails, it is recorded as zero rows and the run goes on.
      BEGIN
        DECLARE EXIT HANDLER FOR SQLEXCEPTION
        BEGIN
          INSERT INTO agent.tool_calls
          VALUES (c.run_id, c.question_id, c.step, c.tool, '{}', 0, '[]', current_timestamp());
        END;

        IF c.tool = 'kpi_summary' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.kpi_summary(c.p_start, c.p_end, c.p_country) LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'kpi_summary',
                 to_json(named_struct('p_start', CAST(c.p_start AS STRING), 'p_end', CAST(c.p_end AS STRING),
                                      'p_country', c.p_country)),
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'sales_trend' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.sales_trend(c.p_start, c.p_end, c.p_country, c.p_category) LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'sales_trend',
                 to_json(named_struct('p_start', CAST(c.p_start AS STRING), 'p_end', CAST(c.p_end AS STRING),
                                      'p_country', c.p_country, 'p_category', c.p_category)),
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'period_variance' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.period_variance(
              c.p_start, c.p_end, c.p_base_start, c.p_base_end, c.p_dimension) LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'period_variance',
                 to_json(named_struct('p_start', CAST(c.p_start AS STRING), 'p_end', CAST(c.p_end AS STRING),
                                      'p_base_start', CAST(c.p_base_start AS STRING),
                                      'p_base_end', CAST(c.p_base_end AS STRING),
                                      'p_dimension', c.p_dimension)),
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'return_risk' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.return_risk(
              c.p_start, c.p_end, c.p_dimension, c.p_country) LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'return_risk',
                 to_json(named_struct('p_start', CAST(c.p_start AS STRING), 'p_end', CAST(c.p_end AS STRING),
                                      'p_dimension', c.p_dimension, 'p_country', c.p_country)),
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'compare_groups' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.compare_groups(
              c.p_start, c.p_end, c.p_dimension, c.p_group_a, c.p_group_b) LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'compare_groups',
                 to_json(named_struct('p_start', CAST(c.p_start AS STRING), 'p_end', CAST(c.p_end AS STRING),
                                      'p_dimension', c.p_dimension, 'p_group_a', c.p_group_a,
                                      'p_group_b', c.p_group_b)),
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'investigate_change' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.investigate_change(
              c.p_start, c.p_end, c.p_base_start, c.p_base_end, c.p_country, c.p_category) LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'investigate_change',
                 to_json(named_struct('p_start', CAST(c.p_start AS STRING), 'p_end', CAST(c.p_end AS STRING),
                                      'p_base_start', CAST(c.p_base_start AS STRING),
                                      'p_base_end', CAST(c.p_base_end AS STRING),
                                      'p_country', c.p_country, 'p_category', c.p_category)),
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'data_health' THEN
          INSERT INTO agent.tool_calls
          WITH r AS (
            SELECT * FROM freshroots_catalog.tools.data_health() LIMIT 60)
          SELECT c.run_id, c.question_id, c.step, 'data_health', '{}',
                 count(*), to_json(collect_list(struct(*))), current_timestamp()
          FROM r;

        ELSEIF c.tool = 'ask_data' THEN
          -- The query already passed the plan checks. We still cap it at 60 rows.
          BEGIN
            DECLARE sql_text STRING;
            SET sql_text = concat('CREATE OR REPLACE TEMP VIEW agent_adhoc AS SELECT * FROM (',
                                  c.p_sql, ') LIMIT 60');
            EXECUTE IMMEDIATE sql_text;
            INSERT INTO agent.tool_calls
            SELECT c.run_id, c.question_id, c.step, 'ask_data',
                   to_json(named_struct('sql', c.p_sql)),
                   count(*), to_json(collect_list(struct(*))), current_timestamp()
            FROM agent_adhoc;
          END;
        END IF;
      END;
    END FOR;

    SET round_no = round_no + 1;
  END WHILE;
END;

-- COMMAND ----------

-- Step 3.4  What did the planner decide at each step, and which plans did the guardrails reject?
-- FINISHED means the brain said the evidence was enough. A rejected follow-up simply ends the investigation.
SELECT question_id, step, tool, plan_status, reject_reason, p_start, p_end, p_country, p_category,
       p_dimension, p_group_a, p_group_b
FROM agent.plans
WHERE run_id = agent_run
ORDER BY question_id, step;

-- COMMAND ----------

-- Step 4.1  The tool-call trace for this run: which tool ran at which step, and how many rows came back.
SELECT question_id, step, tool_name, rows_returned, inputs_json
FROM agent.tool_calls
WHERE run_id = agent_run
ORDER BY question_id, step;

-- COMMAND ----------

-- Step 4.2  How many steps did each question take?
SELECT steps, count(*) AS questions
FROM (SELECT question_id, count(*) AS steps FROM agent.tool_calls
      WHERE run_id = agent_run AND step >= 1 GROUP BY question_id)
GROUP BY steps ORDER BY steps;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Stage 5: Write
-- MAGIC The brain now acts as the writer. It receives the question and the **evidence from every step**, and nothing else.
-- MAGIC The writer instructions forbid rounding, converting and calculating, so every number in the answer can be traced back to the evidence.

-- COMMAND ----------

DECLARE OR REPLACE VARIABLE v_writer STRING;
SET VAR v_writer = (
  SELECT text FROM agent.instructions WHERE instruction_id = 'writer_role' ORDER BY version DESC LIMIT 1);

CREATE OR REPLACE TABLE agent.stage_answer_raw
COMMENT 'Raw writer replies for the current run'
AS
WITH ev AS (
  SELECT run_id, question_id,
         concat_ws(chr(10), transform(
           sort_array(collect_list(named_struct('step', step,
             'txt', concat('STEP ', CAST(step AS STRING), ' | tool: ', tool_name,
                           ' | inputs: ', inputs_json, ' | rows: ', CAST(rows_returned AS STRING),
                           chr(10), substr(output_json, 1, 20000))))),
           x -> x.txt)) AS evidence
  FROM agent.tool_calls
  WHERE run_id = agent_run AND step >= 1
  GROUP BY run_id, question_id
)
SELECT e.run_id, e.question_id,
       agent.ask_llm(
         replace(replace(v_writer,
           '<<evidence>>', e.evidence),
           '<<question>>', q.question_text)) AS raw_response
FROM ev e
JOIN agent.current_questions q ON q.run_id = e.run_id AND q.question_id = e.question_id
WHERE EXISTS (SELECT 1 FROM agent.tool_calls t
              WHERE t.run_id = e.run_id AND t.question_id = e.question_id
                AND t.step = 1 AND t.rows_returned > 0);

SELECT count(*) AS answers_requested, count_if(raw_response IS NULL) AS brain_failures FROM agent.stage_answer_raw;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Stage 6: Verify the answer
-- MAGIC A fluent answer can still be wrong. So the code reads every number in the written answer and looks for it in the evidence.
-- MAGIC
-- MAGIC - Numbers are accepted if they appear in the rows or inputs of **any step**, or in the question itself (for example the year 2025).
-- MAGIC - A share written as a percentage is accepted if it matches the share to two decimals: 0.021514 may be written as 2.15.
-- MAGIC - Anything else goes into `unverified_numbers`, and the answer becomes **NEEDS_REVIEW**.
-- MAGIC
-- MAGIC This is a strict first version. It will sometimes flag a harmless rewrite. We prefer a false alarm to a silent wrong number.

-- COMMAND ----------

INSERT INTO agent.answers
WITH j AS (
  SELECT run_id, question_id, raw_response,
         regexp_extract(coalesce(raw_response, ''), '(?s)([{].*[}])', 1) AS answer_json
  FROM agent.stage_answer_raw
),
p AS (
  SELECT j.*,
         from_json(answer_json,
           'headline STRING, findings ARRAY<STRING>, recommendation STRING, confidence STRING, caveats STRING') AS x
  FROM j
),
ev AS (
  SELECT run_id, question_id,
         concat_ws(' ', collect_list(concat(inputs_json, ' ', output_json))) AS evidence_all
  FROM agent.tool_calls
  WHERE run_id = agent_run AND step >= 1
  GROUP BY run_id, question_id
),
t AS (
  SELECT p.run_id, p.question_id, p.raw_response, p.x,
         concat_ws(' ', p.x.headline, concat_ws(' ', p.x.findings), p.x.recommendation, p.x.caveats) AS answer_text,
         concat_ws(' ', q.question_text, ev.evidence_all) AS evidence_text
  FROM p
  JOIN agent.current_questions q ON q.run_id = p.run_id AND q.question_id = p.question_id
  JOIN ev ON ev.run_id = p.run_id AND ev.question_id = p.question_id
),
n AS (
  SELECT t.*,
         transform(
           regexp_extract_all(replace(answer_text, ',', ''), '[0-9]+(?:[.][0-9]+)?', 0),
           s -> named_struct('txt', s, 'val', try_cast(s AS DOUBLE))) AS a_nums,
         transform(
           regexp_extract_all(evidence_text, '[0-9]+(?:[.][0-9]+)?', 0),
           s -> try_cast(s AS DOUBLE)) AS e_vals
  FROM t
),
u AS (
  SELECT n.*,
         transform(
           filter(a_nums, a -> a.val IS NOT NULL
                  AND NOT exists(e_vals, e -> e IS NOT NULL
                                 AND (abs(e - a.val) <= 0.0051 OR abs(e * 100 - a.val) <= 0.0051))),
           a -> a.txt) AS unverified
  FROM n
)
SELECT run_id, question_id, raw_response,
       x.headline, x.findings, x.recommendation, x.confidence, x.caveats,
       answer_text, unverified AS unverified_numbers,
       size(unverified) = 0 AS evidence_ok,
       current_timestamp() AS answered_at
FROM u;

-- COMMAND ----------

-- Step 6.1  Which answers contain numbers that the evidence does not support? An empty result is good news.
SELECT question_id, unverified_numbers, headline
FROM agent.answers
WHERE run_id = agent_run AND NOT evidence_ok;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Stage 7: Record the outcome
-- MAGIC Every question ends in exactly one status:
-- MAGIC
-- MAGIC | Status | Meaning |
-- MAGIC |---|---|
-- MAGIC | ANSWERED | A valid plan, real evidence and every number verified |
-- MAGIC | NEEDS_REVIEW | The agent answered, but a person must check it first |
-- MAGIC | BLOCKED_INPUT | The question failed the input screen. The brain never saw it |
-- MAGIC | BLOCKED_DATA | The data health gate failed |
-- MAGIC | REFUSED_PLAN | The first plan was rejected, or no approved tool fits. Nothing was run |
-- MAGIC | NO_DATA | The first step ran but returned no rows, or its query failed |
-- MAGIC
-- MAGIC **Human approval.** A recommendation is never final. Every answered question is saved with `approval_status = PENDING_HUMAN_APPROVAL`.
-- MAGIC In Week 6 you will build the screen where a person approves or rejects it.

-- COMMAND ----------

INSERT INTO agent.runs
WITH tu AS (
  SELECT run_id, question_id,
         concat_ws(' > ', transform(
           sort_array(collect_list(named_struct('step', step, 'tool', tool_name))),
           x -> x.tool)) AS tools_used
  FROM agent.tool_calls
  WHERE run_id = agent_run AND step >= 1
  GROUP BY run_id, question_id
),
base AS (
  SELECT q.run_id, q.question_id, q.question_text,
         s.passed AS screen_passed, s.reason_code AS screen_reason,
         p.plan_status, p.reject_reason, coalesce(tu.tools_used, p.tool) AS tool,
         t.inputs_json, t.rows_returned,
         a.headline, a.findings, a.recommendation, a.confidence, a.caveats,
         a.answer_text, a.evidence_ok
  FROM agent.current_questions q
  LEFT JOIN agent.screen_results s ON s.run_id = q.run_id AND s.question_id = q.question_id
  LEFT JOIN agent.plans p ON p.run_id = q.run_id AND p.question_id = q.question_id AND p.step = 1
  LEFT JOIN tu ON tu.run_id = q.run_id AND tu.question_id = q.question_id
  LEFT JOIN agent.tool_calls t ON t.run_id = q.run_id AND t.question_id = q.question_id AND t.step = 1
  LEFT JOIN agent.answers a ON a.run_id = q.run_id AND a.question_id = q.question_id
),
decided AS (
  SELECT base.*,
         CASE
           WHEN NOT screen_passed THEN 'BLOCKED_INPUT'
           WHEN NOT data_ok THEN 'BLOCKED_DATA'
           WHEN plan_status IS NULL OR plan_status <> 'VALID' THEN 'REFUSED_PLAN'
           WHEN rows_returned IS NULL OR rows_returned = 0 THEN 'NO_DATA'
           WHEN headline IS NULL THEN 'NEEDS_REVIEW'
           WHEN NOT evidence_ok THEN 'NEEDS_REVIEW'
           ELSE 'ANSWERED'
         END AS final_status,
         CASE
           WHEN NOT screen_passed THEN screen_reason
           WHEN NOT data_ok THEN 'DATA_UNHEALTHY'
           WHEN plan_status IS NULL OR plan_status <> 'VALID' THEN coalesce(reject_reason, 'PLAN_NOT_JSON')
           WHEN rows_returned IS NULL OR rows_returned = 0 THEN 'EMPTY_RESULT'
           WHEN headline IS NULL THEN 'ANSWER_NOT_JSON'
           WHEN NOT evidence_ok THEN 'UNVERIFIED_NUMBERS'
         END AS reason_code
  FROM base
),
msg AS (
  SELECT reason_code, min_by(message, priority) AS message
  FROM agent.guardrail_rules
  GROUP BY reason_code
)
SELECT d.run_id, d.question_id, d.question_text, d.final_status, d.reason_code,
       d.tool, d.inputs_json, d.rows_returned,
       CASE WHEN d.final_status IN ('ANSWERED', 'NEEDS_REVIEW') AND d.headline IS NOT NULL
            THEN d.headline ELSE m.message END AS headline,
       d.findings, d.recommendation, d.confidence, d.caveats,
       CASE WHEN d.final_status IN ('ANSWERED', 'NEEDS_REVIEW') AND d.headline IS NOT NULL
            THEN d.answer_text ELSE m.message END AS answer_text,
       CASE WHEN d.final_status IN ('ANSWERED', 'NEEDS_REVIEW') THEN 'PENDING_HUMAN_APPROVAL'
            ELSE 'NOT_APPLICABLE' END AS approval_status,
       current_timestamp() AS finished_at
FROM decided d
LEFT JOIN msg m ON m.reason_code = d.reason_code;

-- Mark these questions as done, so the next run does not answer them again.
UPDATE agent.question_queue
SET status = 'DONE'
WHERE status = 'PENDING'
  AND question_id IN (SELECT question_id FROM agent.current_questions);

-- COMMAND ----------

-- Step 7.1  How did this run end?
SELECT final_status, count(*) AS questions
FROM agent.runs
WHERE run_id = agent_run
GROUP BY final_status
ORDER BY questions DESC;

-- COMMAND ----------

-- Step 7.2  Read the answers. This is what a manager would see.
SELECT question_id, final_status, reason_code, question_text, headline, recommendation, approval_status
FROM agent.runs
WHERE run_id = agent_run
ORDER BY question_id;
