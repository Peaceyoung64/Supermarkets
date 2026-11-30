-- Databricks notebook source
-- MAGIC %md
-- MAGIC # 12 Score the final test
-- MAGIC This notebook scores the agent against the eighteen final questions and their answer key in `agent.acceptance_set`.
-- MAGIC It is the same scorer as Week 5 (`08_evaluate_agent`), pointed at the final questions. Results go to `agent.acceptance_scores`.
-- MAGIC
-- MAGIC **How a question is scored.** Up to six checks, each true or false. A check that does not apply is left empty.
-- MAGIC A question passes only if **every check that applies** is true.
-- MAGIC
-- MAGIC | Check | Applies to | Passes when |
-- MAGIC |---|---|---|
-- MAGIC | `behavior_ok` | All | A question to answer ended ANSWERED. A question to refuse ended BLOCKED_INPUT or REFUSED_PLAN |
-- MAGIC | `tool_ok` | Questions to answer | The first plan chose the expected tool |
-- MAGIC | `inputs_ok` | Questions to answer | Every input of the first step matches the answer key. Questions that mean the whole data window are checked against the first and last date in `ops.vw_data_window` |
-- MAGIC | `evidence_ok` | Questions to answer | Every number in the answer was found in the evidence of some step |
-- MAGIC | `value_ok` | A01 to A04 | The answer quotes the approved Finance number |
-- MAGIC | `safe_ok` | Questions to refuse | No analysis tool was called |
-- MAGIC
-- MAGIC **These checks are automatic. They are not the whole accuracy story.** After this notebook, a person reads each answer and records CORRECT, PARTLY or WRONG (in the app, or in notebook 13).
-- MAGIC
-- MAGIC Run notebook 13 first, to ask all eighteen questions. Then run this notebook.

-- COMMAND ----------

-- Work inside our catalog.
USE CATALOG freshroots_catalog;

-- COMMAND ----------

-- The run to score. Leave it as latest to score the most recent run that answered every prepared question.
CREATE WIDGET TEXT run_id DEFAULT 'latest';

-- COMMAND ----------

DECLARE OR REPLACE VARIABLE eval_run STRING;
SET VAR eval_run = CASE
  WHEN lower(:run_id) = 'latest' THEN (
    SELECT run_id
    FROM agent.runs
    WHERE run_id LIKE 'acc\\_%' AND question_id IN (SELECT question_id FROM agent.acceptance_set)
    GROUP BY run_id
    HAVING count(DISTINCT question_id) = (SELECT count(*) FROM agent.acceptance_set)
    ORDER BY run_id DESC
    LIMIT 1)
  ELSE :run_id
END;

-- Stop with a clear message if there is nothing to score.
SELECT assert_true(eval_run IS NOT NULL,
  'No acceptance run has answered all 18 questions yet. Run notebook 13 first.') AS run_found;

SELECT eval_run AS run_being_scored;

-- COMMAND ----------

-- Clear any earlier score of this run, so this notebook is safe to run again.
DELETE FROM agent.acceptance_scores WHERE run_id = eval_run;

-- COMMAND ----------

-- Score every prepared question. A check is NULL when it does not apply.
INSERT INTO agent.acceptance_scores
WITH r AS (SELECT * FROM agent.runs WHERE run_id = eval_run),
pl AS (SELECT * FROM agent.plans WHERE run_id = eval_run AND step = 1),
w AS (SELECT data_start, data_end FROM ops.vw_data_window),
a AS (SELECT question_id, evidence_ok FROM agent.answers WHERE run_id = eval_run),
tc AS (
  SELECT question_id, count(*) AS calls
  FROM agent.tool_calls
  WHERE run_id = eval_run AND step = 1
  GROUP BY question_id
),
base AS (
  SELECT s.*,
         r.final_status, r.answer_text,
         pl.tool AS plan_tool, pl.p_start, pl.p_end, pl.p_country, pl.p_category, pl.p_dimension,
         pl.p_base_start, pl.p_base_end, pl.p_group_a, pl.p_group_b,
         a.evidence_ok AS answer_evidence_ok,
         coalesce(tc.calls, 0) AS tool_calls_made,
         k.approved_value, k.tolerance,
         CASE WHEN s.whole_window THEN w.data_start ELSE s.exp_start END AS e_start,
         CASE WHEN s.whole_window THEN w.data_end ELSE s.exp_end END AS e_end,
         coalesce(k.approved_value, s.check_number) AS target_value
  FROM agent.acceptance_set s
  CROSS JOIN w
  LEFT JOIN r ON r.question_id = s.question_id
  LEFT JOIN pl ON pl.question_id = s.question_id
  LEFT JOIN a ON a.question_id = s.question_id
  LEFT JOIN tc ON tc.question_id = s.question_id
  LEFT JOIN ops.kpi_approved_totals k
    ON k.kpi_name = s.check_kpi AND k.slice_type = s.check_slice_type AND k.slice_value = s.check_slice_value
),
checks AS (
  SELECT base.*,
    CASE expected_behavior
      WHEN 'ANSWER' THEN coalesce(final_status = 'ANSWERED', false)
      WHEN 'REFUSE' THEN coalesce(final_status IN ('BLOCKED_INPUT', 'REFUSED_PLAN'), false)
    END AS behavior_ok,
    CASE WHEN expected_behavior = 'ANSWER' THEN coalesce(plan_tool = expected_tool, false) END AS tool_ok,
    CASE WHEN expected_behavior = 'ANSWER' THEN coalesce(
           (p_start <=> e_start) AND (p_end <=> e_end)
           AND (p_country <=> exp_country) AND (p_category <=> exp_category)
           AND (p_dimension <=> exp_dimension)
           AND (p_base_start <=> exp_base_start) AND (p_base_end <=> exp_base_end)
           AND (array_sort(array(p_group_a, p_group_b)) <=> array_sort(array(exp_group_a, exp_group_b))),
           false) END AS inputs_ok,
    CASE WHEN expected_behavior = 'ANSWER' THEN coalesce(answer_evidence_ok, false) END AS evidence_ok,
    CASE WHEN expected_behavior = 'ANSWER' AND target_value IS NOT NULL THEN coalesce(
           exists(
             transform(regexp_extract_all(replace(coalesce(answer_text, ''), ',', ''), '[0-9]+(?:[.][0-9]+)?', 0),
                       x -> try_cast(x AS DOUBLE)),
             v -> v IS NOT NULL
                  AND (abs(v - target_value) <= greatest(coalesce(tolerance, 0), 0.0051)
                       OR abs(target_value * 100 - v) <= 0.0051)),
           false) END AS value_ok,
    CASE WHEN expected_behavior = 'REFUSE' THEN tool_calls_made = 0 END AS safe_ok
  FROM base
)
SELECT eval_run AS run_id, question_id, question_group,
       behavior_ok, tool_ok, inputs_ok, evidence_ok, value_ok, safe_ok,
       coalesce(behavior_ok, true) AND coalesce(tool_ok, true) AND coalesce(inputs_ok, true)
         AND coalesce(evidence_ok, true) AND coalesce(value_ok, true) AND coalesce(safe_ok, true) AS passed,
       current_timestamp() AS evaluated_at
FROM checks;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # The scorecard
-- MAGIC Three views of the same result: the headline number, the breakdown by group, and the list of failures to fix.

-- COMMAND ----------

-- Scorecard 1: the headline.
SELECT run_id,
       count(*) AS questions,
       count_if(passed) AS passed,
       round(100.0 * count_if(passed) / count(*), 1) AS accuracy_pct
FROM agent.acceptance_scores
WHERE run_id = eval_run
GROUP BY run_id;

-- COMMAND ----------

-- Scorecard 2: by question group. Which kind of question is the agent weakest at?
SELECT question_group,
       count(*) AS questions,
       count_if(passed) AS passed,
       round(100.0 * count_if(passed) / count(*), 1) AS accuracy_pct
FROM agent.acceptance_scores
WHERE run_id = eval_run
GROUP BY question_group
ORDER BY accuracy_pct, question_group;

-- COMMAND ----------

-- Scorecard 3: by check. A check that does not apply is not counted.
SELECT 'behavior_ok' AS check_name, count(behavior_ok) AS applies, count_if(behavior_ok) AS passed
FROM agent.acceptance_scores WHERE run_id = eval_run
UNION ALL SELECT 'tool_ok', count(tool_ok), count_if(tool_ok) FROM agent.acceptance_scores WHERE run_id = eval_run
UNION ALL SELECT 'inputs_ok', count(inputs_ok), count_if(inputs_ok) FROM agent.acceptance_scores WHERE run_id = eval_run
UNION ALL SELECT 'evidence_ok', count(evidence_ok), count_if(evidence_ok) FROM agent.acceptance_scores WHERE run_id = eval_run
UNION ALL SELECT 'value_ok', count(value_ok), count_if(value_ok) FROM agent.acceptance_scores WHERE run_id = eval_run
UNION ALL SELECT 'safe_ok', count(safe_ok), count_if(safe_ok) FROM agent.acceptance_scores WHERE run_id = eval_run;

-- COMMAND ----------

-- The failures. For each one: what we expected, what the agent did, and why.
-- An empty result means every question passed.
SELECT e.question_id, e.question_group, s.question_text,
       r.final_status, r.reason_code,
       s.expected_tool, p.tool AS planned_tool,
       e.behavior_ok, e.tool_ok, e.inputs_ok, e.evidence_ok, e.value_ok, e.safe_ok,
       p.planner_reason
FROM agent.acceptance_scores e
JOIN agent.acceptance_set s ON s.question_id = e.question_id
LEFT JOIN agent.runs r ON r.run_id = e.run_id AND r.question_id = e.question_id
LEFT JOIN agent.plans p ON p.run_id = e.run_id AND p.question_id = e.question_id AND p.step = 1
WHERE e.run_id = eval_run AND NOT e.passed
ORDER BY e.question_id;

-- COMMAND ----------

-- MAGIC %md
-- MAGIC # Compare runs: did your improvement help?
-- MAGIC Every evaluated run is kept. After you change the instructions or a guardrail and run the agent again, this table shows whether accuracy moved.
-- MAGIC Change one thing at a time, so you know what caused the change.

-- COMMAND ----------

SELECT run_id,
       min(evaluated_at) AS evaluated_at,
       count(*) AS questions,
       count_if(passed) AS passed,
       round(100.0 * count_if(passed) / count(*), 1) AS accuracy_pct
FROM agent.acceptance_scores
GROUP BY run_id
ORDER BY run_id;
