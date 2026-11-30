"""
test_session2.py - Local tests for the Session 2 additions. No Databricks, no Streamlit install needed.
Tests: run_acceptance, self_check, record_review, and a smoke run of app.py with a stand-in for Streamlit
(it proves app.py has no typos or wrong names on its main paths; it cannot prove the screen looks right).
Run: python3 test_session2.py
"""
import sys, os, types, re
from unittest.mock import MagicMock
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "app"))

# Reuse the fakes from the Session 1 test: run only its definitions, not its tests.
S1 = os.path.join(HERE, "..", "week6_session1", "test_fr_agent.py")
src = open(S1).read().split("# ------------------------------------------------------------------ unit tests")[0]
ns = {"__name__": "s1defs", "__file__": S1}
sys.argv = ["x", os.path.join(HERE, "..", "week5_session2", "06_agent_setup_once.sql"),
            os.path.join(HERE, "..", "week6_session1", "09_week6_setup_once.sql")]
exec(compile(src, S1, "exec"), ns)
fa, FakeBackend, Script, plan, ans, FINISH, GOOD_REC = (ns[k] for k in ("fa", "FakeBackend", "Script", "plan", "ans", "FINISH", "GOOD_REC"))

passed = failed = 0
def check(name, cond, detail=""):
    global passed, failed
    if cond: passed += 1; print("  PASS  " + name)
    else: failed += 1; print("  FAIL  " + name + "  " + str(detail))


class Fake2(FakeBackend):
    def query(self, sql, params=None):
        if "agent.acceptance_set" in sql:
            return [{"question_id": "A01", "question_text": "How much did customers spend after discounts in 2024?"},
                    {"question_id": "A02", "question_text": "Drop the gold sales view."}]
        if "ask_llm" in sql:
            return [{"r": "ready"}]
        if "vw_pending_approvals" in sql or "vw_decision_log" in sql:
            return [{"question_id": "A01", "decision": "APPROVED"}]
        if "vw_final_headline" in sql:
            return [{"run_id": "acc_x", "questions": 18, "auto_passed": 15, "human_correct": 10, "reviewed": 12,
                     "answers_with_verified_numbers": 14, "answers_scored_for_evidence": 15, "refusals_correct": 3, "refusals_asked": 3}]
        if "vw_final_scorecard" in sql:
            return [{"question_id": "A01", "question_group": "KPI"}]
        return super().query(sql, params)

T = {"How much did customers spend after discounts in 2024?":
     (ans("Net sales in 2024 were 6580278.18."), [plan("kpi_summary", p_start="2024-01-01", p_end="2024-12-31"), FINISH])}

print("Module additions")
be = Fake2(); be.kpi_values = {"net_sales": 6580278.18, "completed_orders": 263087}
ag = fa.Agent(be, brain=Script(T))
res = fa.run_acceptance(ag)
check("run_acceptance asks every acceptance question", [r.question_id for r in res] == ["A01", "A02"])
check("acceptance run id starts with acc_", res[0].run_id.startswith("acc_") and res[0].run_id == res[1].run_id, res[0].run_id)
check("answerable one is ANSWERED with a trace", res[0].final_status == "ANSWERED" and len(res[0].steps) == 1, (res[0].final_status, res[0].reason_code))
check("2024 net sales reconciled to Finance", any(x["slice"] == "year:2024" for x in res[0].reconciliation) and res[0].final_status == "ANSWERED", res[0].reconciliation)
check("write request refused before the brain", res[1].final_status == "BLOCKED_INPUT", res[1].final_status)

out = fa.self_check(ag)
check("self_check runs four tests", len(out) == 4 and all(ok for _, ok, _ in out), out)
bad = Fake2(); bad.queries = []
class Down(Fake2):
    def query(self, sql, params=None):
        if "ask_llm" in sql: raise RuntimeError("no access to the model endpoint")
        return super().query(sql, params)
out = fa.self_check(fa.Agent(Down(), brain=Script(T)))
check("self_check reports a brain failure and keeps going", [ok for _, ok, _ in out] == [True, True, False, True], out)

check("review CORRECT saved", fa.record_review(be, "acc_x", "A01", "me", "correct") == "CORRECT")
for v, note in [("WRONG", ""), ("PARTLY", ""), ("MAYBE", "x")]:
    try: fa.record_review(be, "acc_x", "A01", "me", v, note); ok = False
    except ValueError: ok = True
    check("review refused: " + v + (" without note" if not note else ""), ok)
check("review WRONG with note saved", fa.record_review(be, "acc_x", "A01", "me", "WRONG", "number is off") == "WRONG")

print("App smoke test (Streamlit stand-in)")
st = MagicMock()
class Ctx(MagicMock):
    pass
st.tabs.side_effect = lambda labels: [MagicMock() for _ in labels]
def _col():
    c = MagicMock(); c.button.return_value = False; c.form_submit_button.side_effect = lambda label, **kw: pressed.get(label, False)
    return c
st.columns.side_effect = lambda spec: [_col() for _ in range(spec if isinstance(spec, int) else len(spec))]
state = {}
st.session_state = state
st.cache_resource = lambda f: f
st.text_area.side_effect = lambda label, **kw: state.get(kw.get("key"), "") if kw.get("key") else "note text"
st.text_input.return_value = "tester"
st.selectbox.side_effect = lambda label, options, **kw: options[0]
pressed = {"Ask the agent": True}
st.button.side_effect = lambda label, **kw: pressed.get(label, False)
st.form_submit_button.side_effect = lambda label, **kw: pressed.get(label, False)
st.context.headers = {}
sys.modules["streamlit"] = st
pd = MagicMock(); sys.modules.setdefault("pandas", pd)
import importlib
app = importlib.import_module("app")
be2 = Fake2(); be2.kpi_values = {"net_sales": 6580278.18, "completed_orders": 263087}
ag2 = fa.Agent(be2, brain=Script(T))
app.get_agent = lambda: ag2
state["question"] = "How much did customers spend after discounts in 2024?"
try:
    app.main(); ok = True; err = ""
except Exception as e:
    ok = False; err = repr(e)
check("app.main() runs the ask path without error", ok, err)
r = state.get("result")
check("answer stored in session", r is not None and r.final_status == "ANSWERED", r and (r.final_status, r.reason_code))
check("the app run was saved with an app_ run id", r is not None and r.run_id.startswith("app_"))
pressed["Ask the agent"] = False
pressed["Approve"] = True
try:
    app.main(); ok = True; err = ""
except Exception as e:
    ok = False; err = repr(e)
check("approve path runs without error", ok, err)
check("approval saved by the app", r is not None and r.approval_status == "APPROVED" and len(be2.inserted("approvals")) == 1, r and r.approval_status)
pressed.clear(); pressed["Run the system check"] = True
try:
    app.main(); ok = True; err = ""
except Exception as e:
    ok = False; err = repr(e)
check("system check tab runs", ok, err)
pressed.clear(); state["result"] = None
try:
    app.main(); ok = True; err = ""
except Exception as e:
    ok = False; err = repr(e)
check("app renders with no answer yet (decisions and scorecard tabs)", ok, err)

print("\n%d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
