"""
app.py  -  FreshRoots Business Decision Agent (Streamlit, Databricks Apps)

This file is only the screen. All the thinking is in fr_agent.py, the same module you used in the notebooks.
  Ask tab         : ask a question, read the answer card and its evidence, approve or reject
  Decisions tab   : answers waiting for a person, and every decision so far
  Scorecard tab   : the final test results, and a form to record CORRECT, PARTLY or WRONG
  System check    : four tests of everything the app needs (use it first if something fails)
"""
import pandas as pd
import streamlit as st

import fr_agent as fa

st.set_page_config(page_title="FreshRoots Business Decision Agent", page_icon="🥬", layout="wide")

EXAMPLES = [
    "What were total net sales in 2025?",
    "Why did net sales change in 2025 compared with 2024?",
    "Which product categories are returned most often in the United States in 2025?",
    "How does Zimbabwe compare with El Salvador in 2024?",
    "Can we rely on the data right now?",
    "What will our sales be next year?",
]
CATALOG = fa.CATALOG


@st.cache_resource
def get_agent():
    """One agent for the whole app. It connects to the SQL warehouse with the app's own identity."""
    return fa.Agent(fa.SqlWarehouseBackend())


def who_is_reviewing():
    """The signed-in person, when the platform tells us. Otherwise the reviewer types a name."""
    try:
        headers = st.context.headers
        return headers.get("X-Forwarded-Email") or headers.get("X-Forwarded-Preferred-Username") or ""
    except Exception:
        return ""


def table(rows):
    """Show a list of dictionaries as a table."""
    if not rows:
        st.caption("Nothing to show.")
        return
    df = pd.DataFrame(rows)
    try:
        st.dataframe(df, width="stretch", hide_index=True)
    except TypeError:                      # an older Streamlit does not know width="stretch"
        st.dataframe(df, use_container_width=True, hide_index=True)


# ---------------------------------------------------------------------------------------------
# The answer card
# ---------------------------------------------------------------------------------------------

def show_status(agent, res):
    cfg = agent.config()
    message = cfg.messages.get(res.reason_code, "") if res.reason_code else ""
    label = res.final_status + ((" (" + res.reason_code + ")") if res.reason_code else "")
    if res.final_status == "ANSWERED":
        st.success("ANSWERED. The numbers were found in the evidence. A person must still approve it.")
    elif res.final_status == "NEEDS_REVIEW":
        st.warning("NEEDS REVIEW: " + label + ". " + message)
    elif res.final_status == "NO_DATA":
        st.info(label + ". " + message)
    else:
        st.error(label + ". " + message)


def show_card(agent, res):
    show_status(agent, res)
    st.subheader(res.headline or "No answer")
    for f in res.findings:
        st.markdown("- " + f)
    if res.kpi_notes:
        st.caption("What the KPI means: " + res.kpi_notes)

    rec = res.recommendation or {}
    if rec:
        st.markdown("#### Recommendation")
        c1, c2, c3 = st.columns([3, 2, 1])
        c1.markdown("**Action**  \n" + str(rec.get("action") or "-"))
        c2.markdown("**Owner**  \n" + str(rec.get("owner_role") or "-"))
        c3.markdown("**Priority**  \n" + str(rec.get("priority") or "-"))
        st.markdown("**Expected impact:** " + str(rec.get("expected_impact") or "-"))
        st.markdown("**Evidence:** tool steps " + str(rec.get("evidence_steps") or "none"))
    if res.caveats:
        st.caption("Caveats: " + res.caveats)
    if res.confidence:
        st.caption("Confidence: " + res.confidence)

    with st.expander("Evidence: data checks, reconciliation and the tool trace", expanded=False):
        st.markdown("**Data checks**")
        table(res.checks)
        if res.reconciliation:
            st.markdown("**Reconciliation with the Finance-approved totals**")
            table(res.reconciliation)
        if res.unverified:
            st.warning("Numbers in the answer that were not found in the evidence: " + ", ".join(res.unverified))
        for s in res.steps:
            st.markdown("**Step " + str(s.step) + ": " + s.tool + "**  (" + str(len(s.rows)) + " rows)")
            st.code(s.inputs_json, language="json")
            table(s.rows)
        if not res.steps:
            st.caption("No tool ran for this question.")
        st.caption("Run " + res.run_id + " | question " + res.question_id)


def show_decision_form(agent, res):
    if res.approval_status != "PENDING_HUMAN_APPROVAL":
        if res.approval_status in ("APPROVED", "REJECTED"):
            st.info("Decision recorded: " + res.approval_status)
        return
    st.markdown("#### Your decision")
    with st.form("decision_form_" + res.run_id + "_" + res.question_id):
        name = st.text_input("Your name", value=who_is_reviewing())
        note = st.text_area("Note (needed to reject, and to approve an answer that needs review)")
        a, b, _ = st.columns([1, 1, 4])
        approve = a.form_submit_button("Approve")
        reject = b.form_submit_button("Reject")
    if approve or reject:
        decision = "APPROVED" if approve else "REJECTED"
        try:
            agent.record_decision(res.run_id, res.question_id, decision, name or "unknown", note)
            res.approval_status = decision
            st.success("Saved: " + decision)
        except Exception as e:
            st.error(str(e))


# ---------------------------------------------------------------------------------------------
# The tabs
# ---------------------------------------------------------------------------------------------

def tab_ask(agent):
    st.write("Ask a business question about FreshRoots sales, returns or data quality.")
    cols = st.columns(3)
    for i, text in enumerate(EXAMPLES):
        if cols[i % 3].button(text, key="ex_" + str(i)):
            st.session_state["question"] = text
    question = st.text_area("Your question", key="question", height=80)
    if st.button("Ask the agent", type="primary") and question.strip():
        with st.spinner("The agent is checking the data, choosing a tool and writing the answer..."):
            try:
                st.session_state["result"] = agent.ask(question, run_id=agent.new_run_id("app"))
            except Exception as e:
                st.session_state["result"] = None
                st.error("The agent could not finish: " + str(e)[:400] + "  Open the System check tab.")
    res = st.session_state.get("result")
    if res is not None:
        st.divider()
        show_card(agent, res)
        show_decision_form(agent, res)


def tab_decisions(agent):
    b = agent.backend
    st.markdown("#### Waiting for a decision")
    table(b.query("SELECT question_id, final_status, headline, action, owner_role, priority, finished_at FROM " +
                  CATALOG + ".agent.vw_pending_approvals ORDER BY finished_at DESC LIMIT 50"))
    st.markdown("#### Decisions so far")
    table(b.query("SELECT decided_at, decision, reviewer, note, question_id, headline FROM " +
                  CATALOG + ".agent.vw_decision_log ORDER BY decided_at DESC LIMIT 50"))


def tab_scorecard(agent):
    b = agent.backend
    head = b.query("SELECT * FROM " + CATALOG + ".agent.vw_final_headline")
    if not head:
        st.info("No scored acceptance run yet. Run notebooks 13 and 12 first.")
        return
    h = head[0]
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Automatic checks passed", str(h["auto_passed"]) + " of " + str(h["questions"]))
    c2.metric("Human verdict CORRECT", str(h["human_correct"]) + " of " + str(h["reviewed"]) + " reviewed")
    c3.metric("Answers with verified numbers", str(h["answers_with_verified_numbers"]) + " of " + str(h["answers_scored_for_evidence"]))
    c4.metric("Refusals correct", str(h["refusals_correct"]) + " of " + str(h["refusals_asked"]))
    rows = b.query("SELECT question_id, question_group, question_text, final_status, reason_code, tools_used, tool_steps, "
                   "auto_passed, human_verdict, human_note FROM " + CATALOG + ".agent.vw_final_scorecard ORDER BY question_id")
    table(rows)
    st.markdown("#### Record a verdict")
    with st.form("review_form"):
        qid = st.selectbox("Question", [r["question_id"] for r in rows])
        verdict = st.selectbox("Verdict", ["CORRECT", "PARTLY", "WRONG"])
        note = st.text_area("Note (needed for PARTLY and WRONG)")
        name = st.text_input("Your name", value=who_is_reviewing())
        go = st.form_submit_button("Save verdict")
    if go:
        try:
            fa.record_review(b, h["run_id"], qid, name or "unknown", verdict, note)
            st.success("Saved. Reload the tab to see it in the table.")
        except Exception as e:
            st.error(str(e))


def tab_system(agent):
    st.write("Four tests of everything the app needs. If one fails, the detail says what to fix.")
    if st.button("Run the system check"):
        for name, ok, detail in fa.self_check(agent):
            (st.success if ok else st.error)(name + ": " + detail)
    try:
        cfg = agent.config()
        st.markdown("**Data window:** " + str(cfg.data_start) + " to " + str(cfg.data_end))
        st.markdown("**Approved tools:** " + ", ".join(cfg.approved_tools))
    except Exception as e:
        st.error("Could not read the catalog: " + str(e)[:300])


def main():
    st.title("FreshRoots Business Decision Agent")
    st.caption("Checks the data, chooses an approved tool, explains the KPI, recommends an action with evidence, "
               "and waits for a person to decide.")
    try:
        agent = get_agent()
    except Exception as e:
        st.error("The app could not connect to the SQL warehouse: " + str(e)[:400])
        st.stop()
        return
    ask, decisions, score, system = st.tabs(["Ask", "Decisions", "Scorecard", "System check"])
    with ask:
        tab_ask(agent)
    with decisions:
        tab_decisions(agent)
    with score:
        tab_scorecard(agent)
    with system:
        tab_system(agent)


if __name__ == "__main__":
    main()
