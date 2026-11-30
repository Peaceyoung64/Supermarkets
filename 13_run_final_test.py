# Databricks notebook source
# MAGIC %md
# MAGIC # 13 Run the final test
# MAGIC Today you test the complete agent on **eighteen questions it has not been tuned on**, then record the evidence for the final presentation.
# MAGIC
# MAGIC | Step | What you do | Where the evidence goes |
# MAGIC |---|---|---|
# MAGIC | 1 | Start the agent and run the self-check | Printed |
# MAGIC | 2 | Ask the eighteen questions | `agent.runs`, `agent.plans`, `agent.tool_calls`, `agent.answers` |
# MAGIC | 3 | Score them: run notebook `12_score_acceptance_test` | `agent.acceptance_scores` |
# MAGIC | 4 | Read each answer and record CORRECT, PARTLY or WRONG | `agent.acceptance_review` |
# MAGIC | 5 | Read the final scorecard | `agent.vw_final_scorecard`, `agent.vw_final_headline` |
# MAGIC
# MAGIC `fr_agent.py` must be in the same workspace folder as this notebook. Use the **new** copy from Session 2 (it adds the self-check, the acceptance run and the review function). It still works with everything from Session 1.

# COMMAND ----------

import importlib
import fr_agent
importlib.reload(fr_agent)
from fr_agent import Agent, SparkBackend, show, self_check, run_acceptance, record_review

agent = Agent(SparkBackend(spark))
for name, ok, detail in self_check(agent):
    print("OK   " if ok else "FAIL ", name, "|", detail)

# COMMAND ----------

# MAGIC %md
# MAGIC # Step 2: Ask the eighteen questions
# MAGIC This takes about ten to twenty minutes on Free Edition. All eighteen answers share one run id that starts with `acc_`.
# MAGIC If the brain reports a rate limit, wait a minute and run the cell again. It asks every question each time, under a new run id.

# COMMAND ----------

results = run_acceptance(agent)

from collections import Counter
print(Counter(r.final_status for r in results))
print("Run id:", results[0].run_id)

# COMMAND ----------

# MAGIC %md
# MAGIC # Step 3: Score the run
# MAGIC Now open and run **`12_score_acceptance_test`**. Leave the `run_id` box on `latest`. Come back here when it has finished.

# COMMAND ----------

# MAGIC %md
# MAGIC # Step 4: A person checks every answer
# MAGIC The automatic score says the agent chose the right tool and quoted numbers it found. It cannot say that the answer is **right for the business**. You do that.
# MAGIC
# MAGIC For each answer: read it, open the evidence (the tool trace), and if you can, check one number yourself with a short query on the Gold tables.
# MAGIC Then choose a verdict:
# MAGIC
# MAGIC | Verdict | Meaning |
# MAGIC |---|---|
# MAGIC | CORRECT | The headline, the numbers and the recommendation are right and supported |
# MAGIC | PARTLY | Mostly right, but something is missing, vague or wrong. A note is needed |
# MAGIC | WRONG | The answer would mislead a manager. A note is needed |
# MAGIC
# MAGIC A correct **refusal** is CORRECT. A question that was answered when it should have been refused is WRONG.

# COMMAND ----------

# The answers to read. Scroll right for the recommendation and the evidence.
display(spark.sql("""
  SELECT s.question_id, s.question_group, s.question_text, s.final_status, s.reason_code, s.headline,
         s.tools_used, s.tool_steps, s.auto_passed, s.human_verdict
  FROM freshroots_catalog.agent.vw_final_scorecard s
  ORDER BY s.question_id"""))

# COMMAND ----------

# Look inside one answer: change the question id, then run the cell.
question_id = "A01"
run_id = results[0].run_id

display(spark.sql(f"""
  SELECT step, tool_name, rows_returned, inputs_json
  FROM freshroots_catalog.agent.tool_calls
  WHERE run_id = '{run_id}' AND question_id = '{question_id}' ORDER BY step"""))
display(spark.sql(f"""
  SELECT headline, findings, action, owner_role, priority, expected_impact, evidence_steps, kpi_notes
  FROM freshroots_catalog.agent.vw_recommendation_card
  WHERE run_id = '{run_id}' AND question_id = '{question_id}'"""))

# COMMAND ----------

# Record your verdict for the question above. Change the verdict and the note, run the cell, then pick the next question.
reviewer = spark.sql("SELECT current_user() AS u").collect()[0]["u"]

record_review(agent.backend, run_id, question_id, reviewer,
              verdict="CORRECT",
              note="Checked net sales against the approved Finance total.")

# COMMAND ----------

# MAGIC %md
# MAGIC # Step 5: The final scorecard
# MAGIC This is the table for the final presentation. Take the numbers from here, not from memory.

# COMMAND ----------

display(spark.sql("SELECT * FROM freshroots_catalog.agent.vw_final_headline"))

# COMMAND ----------

display(spark.sql("""
  SELECT question_group, count(*) AS questions, count_if(auto_passed) AS auto_passed,
         count_if(human_verdict = 'CORRECT') AS human_correct, count_if(human_verdict IS NOT NULL) AS reviewed
  FROM freshroots_catalog.agent.vw_final_scorecard
  GROUP BY question_group ORDER BY question_group"""))

# COMMAND ----------

# The failures, with the reason. Each one is a finding for the presentation, not a secret.
display(spark.sql("""
  SELECT question_id, question_text, final_status, reason_code, tool_ok, inputs_ok, evidence_ok, value_ok, safe_ok,
         human_verdict, human_note
  FROM freshroots_catalog.agent.vw_final_scorecard
  WHERE NOT auto_passed OR human_verdict IN ('PARTLY', 'WRONG')
  ORDER BY question_id"""))
