"""
fr_agent.py  -  The FreshRoots Business Decision Agent (Week 6, Session 1)

One file. It runs in a Databricks notebook (use %run) and, in Session 2, inside the Databricks App (use import).

The agent works in seven stages, the same seven as Week 5:
    1 Screen  ->  2 Gate (validate data)  ->  3 Plan  ->  4 Act (repeat up to 3 steps)
    ->  5 Write  ->  6 Verify  ->  7 Record
and then a PERSON approves or rejects the recommendation (record_decision).

Rules that never change:
  * The brain (the language model) only does two jobs: choose the next step, and write words.
  * Code checks every plan before anything runs, and every number before an answer is accepted.
  * The brain never touches the data. Only approved tools and checked queries do.

How to read this file: each stage is one small function. The numbered banners tell you where you are.
"""

import json
import re
import uuid
import time
import datetime as dt
from decimal import Decimal
from dataclasses import dataclass, field

CATALOG = "freshroots_catalog"

# The tables that the ask_data tool may read. Sales and refunds come only through the two rule views.
GOLD_ALLOWED = [
    "gold.vw_sales_lines", "gold.vw_refunds_approved", "gold.dim_date", "gold.dim_store",
    "gold.dim_customer", "gold.dim_product", "gold.dim_order_profile",
    CATALOG + ".gold.vw_sales_lines", CATALOG + ".gold.vw_refunds_approved",
    CATALOG + ".gold.dim_date", CATALOG + ".gold.dim_store", CATALOG + ".gold.dim_customer",
    CATALOG + ".gold.dim_product", CATALOG + ".gold.dim_order_profile",
]
GOLD_TABLES_SHOWN = ["vw_sales_lines", "vw_refunds_approved", "dim_date", "dim_store",
                     "dim_customer", "dim_product", "dim_order_profile"]

DATE_TOOLS = ("kpi_summary", "sales_trend", "period_variance", "return_risk",
              "compare_groups", "investigate_change")
BASE_TOOLS = ("period_variance", "investigate_change")
EMPTY_WORDS = ("", "null", "none", "n/a")
PRIORITIES = ("high", "medium", "low")


# =====================================================================================
# PART A.  Talking to Databricks.  Two small classes. Nothing else in the file knows how.
# =====================================================================================

class SparkBackend:
    """Runs SQL through the notebook's own Spark session. Use this in notebooks."""

    def __init__(self, spark):
        self.spark = spark
        # The agent's queries name tables like gold.vw_sales_lines, so work inside the FreshRoots catalog.
        spark.sql("USE CATALOG " + CATALOG)

    def query(self, sql, params=None):
        df = self.spark.sql(sql, args=params) if params else self.spark.sql(sql)
        return [row.asDict(recursive=True) for row in df.collect()]

    def execute(self, sql, params=None):
        self.query(sql, params)


class SqlWarehouseBackend:
    """Runs SQL through a SQL warehouse. The Databricks App uses this one (Week 6, Session 2).

    Inside an app, the app's own identity is used: Config() finds it from the environment the platform sets.
    The warehouse id arrives as the WAREHOUSE_ID variable, which app.yaml fills from the warehouse resource.
    Needs the packages databricks-sql-connector and databricks-sdk (listed in requirements.txt).
    """

    def __init__(self, warehouse_id=None, http_path=None, host=None):
        import os
        from databricks import sql                 # imported here so notebooks do not need the packages
        from databricks.sdk.core import Config
        self._sql = sql
        self._cfg = Config()
        host = host or self._cfg.host or ""
        self.host = host.replace("https://", "").replace("http://", "").rstrip("/")
        warehouse_id = warehouse_id or os.getenv("WAREHOUSE_ID")
        if not (http_path or warehouse_id):
            raise RuntimeError("No SQL warehouse. Set WAREHOUSE_ID (app.yaml does this from the warehouse resource).")
        self.http_path = http_path or ("/sql/1.0/warehouses/" + warehouse_id)
        self._conn = None

    def _connect(self):
        self._conn = self._sql.connect(
            server_hostname=self.host, http_path=self.http_path, catalog=CATALOG,
            credentials_provider=lambda: self._cfg.authenticate,
            _use_arrow_native_complex_types=False)

    def _run(self, sql, params):
        if self._conn is None:
            self._connect()
        with self._conn.cursor() as cur:
            cur.execute(sql, params or None)
            if cur.description is None:
                return []
            names = [d[0] for d in cur.description]
            return [dict(zip(names, r)) for r in cur.fetchall()]

    def query(self, sql, params=None):
        try:
            return self._run(sql, params)
        except Exception as e:
            lost = any(w in str(e).lower() for w in ("closed", "session", "connection", "expired"))
            if lost and sql.lstrip().upper().startswith(("SELECT", "WITH")):
                self._connect()                    # a long-idle connection was dropped: reconnect once, reads only
                return self._run(sql, params)
            raise

    def execute(self, sql, params=None):
        self.query(sql, params)


class SqlBrain:
    """The brain: one call to the ask_llm function that Week 5 created. Returns text, or None on failure."""

    def __init__(self, backend):
        self.backend = backend

    def ask(self, prompt):
        try:
            rows = self.backend.query("SELECT " + CATALOG + ".agent.ask_llm(:p) AS r", {"p": prompt})
            return rows[0]["r"] if rows else None
        except Exception:
            return None


# =====================================================================================
# PART B.  Small helpers
# =====================================================================================

def lit(value):
    """Turn a checked Python value into a SQL literal. Only used for values the plan check has already approved."""
    if value is None:
        return "NULL"
    if isinstance(value, dt.date):
        return "DATE '" + value.isoformat() + "'"
    text = str(value).replace("\\", "\\\\").replace("'", "''")
    return "'" + text + "'"


def _clean_value(v):
    """Make one value safe for JSON. Decimals and dates become plain numbers and text."""
    if isinstance(v, Decimal):
        return float(v)
    if isinstance(v, float):
        return round(v, 10)
    if isinstance(v, (dt.date, dt.datetime)):
        return v.isoformat()
    return v


def to_json(obj):
    """Compact JSON. Empty (None) fields are left out, the same way Spark's to_json does."""
    def scrub(x):
        if isinstance(x, dict):
            return {k: scrub(_clean_value(v)) for k, v in x.items() if v is not None}
        if isinstance(x, list):
            return [scrub(_clean_value(i)) for i in x]
        return _clean_value(x)
    return json.dumps(scrub(obj), separators=(",", ":"), ensure_ascii=False)


def _blank(v):
    """None, empty text, the word null or none: all mean 'not given'."""
    if v is None:
        return None
    s = str(v).strip()
    return None if s.lower() in EMPTY_WORDS else s


def _date(s):
    """Read YYYY-MM-DD. Returns None if it cannot be read."""
    if s is None or not re.match(r"^\d{4}-\d{1,2}-\d{1,2}$", s):
        return None
    try:
        y, m, d = [int(p) for p in s.split("-")]
        return dt.date(y, m, d)
    except ValueError:
        return None


def _canon(name, known):
    """Fix upper and lower case against the known names. Returns None if the name is not known."""
    if name is None:
        return None
    for k in known:
        if k.lower() == name.lower():
            return k
    return None


def numbers_in(text):
    """Every number in a piece of text. Commas are removed first, so 1,234.50 is read as 1234.5."""
    out = []
    for s in re.findall(r"[0-9]+(?:[.][0-9]+)?", (text or "").replace(",", "")):
        try:
            out.append((s, float(s)))
        except ValueError:
            pass
    return out


# =====================================================================================
# PART C.  Configuration: everything the agent knows, read from the catalog each time it starts.
#          No date, no country and no tool list is typed here.
# =====================================================================================

@dataclass
class Config:
    data_start: dt.date
    data_end: dt.date
    days_with_sales: int
    tools: list               # [{'tool_name','purpose','inputs'}]
    countries: list
    categories: list
    stores: list
    schema_text: str
    planner_text: str
    writer_text: str
    input_rules: list         # [{'pattern','reason_code','priority'}]
    messages: dict            # reason_code -> plain-words message
    kpi_contract: dict        # kpi_name -> {'plain_definition','calculation','calculated_from'}
    approved: list            # rows of ops.kpi_approved_totals
    approved_start: dt.date
    approved_end: dt.date
    roles: list               # [{'role_name','responsibility'}]
    loaded_at: float = field(default_factory=time.time)

    @property
    def approved_tools(self):
        return [t["tool_name"] for t in self.tools]


def load_config(backend):
    q = backend.query
    window = q("SELECT data_start, data_end, days_with_sales FROM " + CATALOG + ".ops.vw_data_window")[0]
    tools = q("SELECT tool_name, purpose, inputs FROM " + CATALOG + ".tools.tool_registry ORDER BY tool_name")
    countries = sorted({r["country"] for r in q("SELECT DISTINCT country FROM " + CATALOG + ".gold.dim_store")})
    categories = sorted({r["category"] for r in q("SELECT DISTINCT category FROM " + CATALOG + ".gold.dim_product")})
    stores = sorted({r["store_name"] for r in q("SELECT DISTINCT store_name FROM " + CATALOG + ".gold.dim_store")})

    cols = q("SELECT table_name, column_name, data_type, ordinal_position FROM " + CATALOG +
             ".information_schema.columns WHERE table_schema = 'gold' AND table_name IN (" +
             ", ".join(lit(t) for t in GOLD_TABLES_SHOWN) + ")")
    by_table = {}
    for c in sorted(cols, key=lambda r: (r["table_name"], r["ordinal_position"])):
        by_table.setdefault(c["table_name"], []).append(c["column_name"] + " " + c["data_type"])
    schema_text = "\n".join("gold." + t + " (" + ", ".join(v) + ")" for t, v in sorted(by_table.items()))

    def latest(instr_id):
        rows = q("SELECT text FROM " + CATALOG + ".agent.instructions WHERE instruction_id = " + lit(instr_id) +
                 " ORDER BY version DESC LIMIT 1")
        if not rows:
            raise RuntimeError("Instruction '" + instr_id + "' is missing. Run 06 and 09 setup first.")
        return rows[0]["text"]

    rules = q("SELECT stage, priority, reason_code, pattern, message FROM " + CATALOG + ".agent.guardrail_rules")
    messages = {}
    for r in sorted(rules, key=lambda r: r["priority"]):
        messages.setdefault(r["reason_code"], r["message"])
    input_rules = [r for r in sorted(rules, key=lambda r: r["priority"]) if r["stage"] == "INPUT" and r["pattern"]]

    contract = {r["kpi_name"]: r for r in q(
        "SELECT kpi_name, plain_definition, calculation, calculated_from FROM " + CATALOG + ".ops.kpi_contract")}
    approved = q("SELECT kpi_name, slice_type, slice_value, approved_value, tolerance FROM " +
                 CATALOG + ".ops.kpi_approved_totals")
    aw = q("SELECT window_start, window_end FROM " + CATALOG + ".ops.kpi_approved_window")[0]
    roles = q("SELECT role_name, responsibility FROM " + CATALOG + ".agent.owner_roles ORDER BY role_name")

    return Config(
        data_start=window["data_start"], data_end=window["data_end"], days_with_sales=window["days_with_sales"],
        tools=tools, countries=countries, categories=categories, stores=stores, schema_text=schema_text,
        planner_text=latest("planner_role"), writer_text=latest("writer_role_w6"),
        input_rules=input_rules, messages=messages, kpi_contract=contract, approved=approved,
        approved_start=aw["window_start"], approved_end=aw["window_end"], roles=roles)


# =====================================================================================
# STAGE 1.  Screen the question.  Plain text patterns. The brain has not seen anything yet.
# =====================================================================================

def screen(question, cfg):
    """Returns (passed, reason_code). The rule with the lowest priority number wins."""
    text = question.lower()
    for rule in cfg.input_rules:
        if re.search(rule["pattern"], text):
            return False, rule["reason_code"]
    return True, None


# =====================================================================================
# STAGE 2.  Validate the data.  The agent never trusts a number before it has checked the data.
# =====================================================================================

@dataclass
class Validation:
    ok: bool
    checks: list              # [{'check_name','status','detail'}]
    health_rows: list


def validate_data(backend, cfg):
    """Three checks: every table balanced, the data window is real, and the approved period is inside the data."""
    health = backend.query("SELECT * FROM " + CATALOG + ".tools.data_health()")
    bad = [h for h in health if h.get("status") != "BALANCED"]
    checks = [{
        "check_name": "health_all_tables_balanced",
        "status": "PASS" if health and not bad else "FAIL",
        "detail": str(len(health) - len(bad)) + " of " + str(len(health)) + " tables balanced"}]
    window_ok = cfg.days_with_sales > 0 and cfg.data_start <= cfg.data_end
    checks.append({
        "check_name": "data_window_is_real",
        "status": "PASS" if window_ok else "FAIL",
        "detail": str(cfg.data_start) + " to " + str(cfg.data_end) + ", " + str(cfg.days_with_sales) + " days with sales"})
    inside = cfg.data_start <= cfg.approved_start and cfg.approved_end <= cfg.data_end
    checks.append({
        "check_name": "approved_period_inside_data",
        "status": "PASS" if inside else "SKIPPED",
        "detail": "Finance totals cover " + str(cfg.approved_start) + " to " + str(cfg.approved_end)})
    ok = checks[0]["status"] == "PASS" and checks[1]["status"] == "PASS"
    return Validation(ok=ok, checks=checks, health_rows=health)


# =====================================================================================
# STAGE 3.  Plan.  The brain proposes. Code disposes.
# =====================================================================================

def build_planner_prompt(cfg, history, question):
    """Fill the blanks in the planner instructions with live facts."""
    tools = "\n".join("- " + t["tool_name"] + ": " + t["purpose"] + " | inputs: " + t["inputs"] for t in cfg.tools)
    text = cfg.planner_text
    for blank, value in [
        ("<<tools>>", tools), ("<<data_start>>", str(cfg.data_start)), ("<<data_end>>", str(cfg.data_end)),
        ("<<countries>>", ", ".join(cfg.countries)), ("<<categories>>", ", ".join(cfg.categories)),
        ("<<stores>>", ", ".join(cfg.stores)), ("<<schema>>", cfg.schema_text),
        ("<<max_steps>>", str(MAX_STEPS_DEFAULT)),
        ("<<history>>", history or "Nothing yet. This is the first step."),
        ("<<question>>", question)]:
        text = text.replace(blank, value)
    return text


MAX_STEPS_DEFAULT = 3

_UNSAFE_WORDS = (r"(^|[^a-z0-9_])(insert|update|delete|drop|create|alter|grant|revoke|merge|truncate|call|copy|set|use|"
                 r"execute|optimize|vacuum|refresh|describe|show|explain|load|into|ai_[a-z_]+|http_request|read_files|"
                 r"bronze|silver|landing|ops|tools|agent|information_schema|system|email|phone|birth_date|full_name|"
                 r"first_name|last_name|address)([^a-z0-9_]|$)")


def check_sql(sql_raw):
    """Read a query that the brain wrote, before it runs. Returns None if it is fine, or a reject code."""
    sq = sql_raw.lower().translate({10: " ", 13: " ", 9: " "})
    if (not re.search(r"^[ ]*(select|with)[ (]", sq)) or re.search(r"[;`]|--|/[*]", sq) or re.search(_UNSAFE_WORDS, sq):
        return "SQL_NOT_SAFE"
    from_ids = [m[1] for m in re.findall(r"(from|join)[ ]+([a-z_][a-z0-9_.]*)", sq)]
    cte_ids = [m[1] for m in re.findall(r"(^|[ ,(])([a-z_][a-z0-9_]*)[ ]+as[ ]*[(]", sq)]
    bad_tables = set(from_ids) - set(GOLD_ALLOWED) - set(cte_ids)
    if (not from_ids) or bad_tables or re.search(
            r"(from|join)[ ]+[a-z_][a-z0-9_.]*([ ]+(as[ ]+)?[a-z_][a-z0-9_]*)?[ ]*,", sq):
        return "SQL_BAD_TABLE"
    return None


def unknown_names_in_sql(sql_raw, cfg):
    """A query may not filter on a country, category or store that FreshRoots does not have.
    The brain would run it, get nothing back, and the agent would look as if it had answered. Refuse it instead."""
    for col, known, code in (("country", cfg.countries, "UNKNOWN_COUNTRY"),
                             ("category", cfg.categories, "UNKNOWN_CATEGORY"),
                             ("store_name", cfg.stores, "UNKNOWN_GROUP")):
        ok = {k.lower() for k in known}
        found = re.findall(r"(?i)\b" + col + r"\s*(?:=|!=|<>)\s*'([^']*)'", sql_raw)
        for lst in re.findall(r"(?i)\b" + col + r"\s+in\s*\(([^)]*)\)", sql_raw):
            found += re.findall(r"'([^']*)'", lst)
        if any(v.strip().lower() not in ok for v in found):
            return code
    return None


@dataclass
class Plan:
    step: int
    raw_response: str
    plan_json: str
    tool: str = None
    p_start: dt.date = None
    p_end: dt.date = None
    p_country: str = None
    p_category: str = None
    p_dimension: str = None
    p_base_start: dt.date = None
    p_base_end: dt.date = None
    p_group_a: str = None
    p_group_b: str = None
    p_sql: str = None
    reason: str = None
    status: str = "REJECTED"      # VALID, REJECTED or FINISHED
    reject_reason: str = None


def parse_plan(raw, step, cfg):
    """Read the brain's reply, apply the rules in order, and return a Plan. The FIRST rule that matches rejects it."""
    p = Plan(step=step, raw_response=raw or "", plan_json="")
    m = re.search(r"(?s)(\{.*\})", raw or "")
    data = None
    if m:
        p.plan_json = m.group(1)
        try:
            data = json.loads(p.plan_json)
        except ValueError:
            data = None
    if not isinstance(data, dict) or data.get("tool") is None:
        p.reject_reason = "PLAN_NOT_JSON"
        return p

    p.reason = None if data.get("reason") is None else str(data.get("reason"))
    tool = str(data.get("tool")).strip().lower()
    p.tool = tool
    s_raw, e_raw = _blank(data.get("p_start")), _blank(data.get("p_end"))
    bs_raw, be_raw = _blank(data.get("p_base_start")), _blank(data.get("p_base_end"))
    country_raw, category_raw = _blank(data.get("p_country")), _blank(data.get("p_category"))
    dim = _blank(data.get("p_dimension"))
    dim = dim.lower() if dim else None
    ga_raw, gb_raw = _blank(data.get("p_group_a")), _blank(data.get("p_group_b"))
    sql_raw = _blank(data.get("p_sql"))

    start, end, base_start, base_end = _date(s_raw), _date(e_raw), _date(bs_raw), _date(be_raw)
    needs_dates = tool in DATE_TOOLS
    needs_base = tool in BASE_TOOLS
    country, category = _canon(country_raw, cfg.countries), _canon(category_raw, cfg.categories)
    known_dim = {"country": cfg.countries, "category": cfg.categories, "store": cfg.stores}.get(dim, [])
    ga, gb = _canon(ga_raw, known_dim), _canon(gb_raw, known_dim)

    reject = None
    if tool in ("none", "finish"):
        if step == 1:
            reject = "NO_APPROVED_TOOL"
        else:
            p.status = "FINISHED"
            return p
    elif tool not in cfg.approved_tools:
        reject = "TOOL_NOT_APPROVED"
    elif needs_dates and (s_raw is None or e_raw is None):
        reject = "MISSING_INPUT"
    elif needs_dates and (start is None or end is None):
        reject = "BAD_DATE"
    elif needs_base and (bs_raw is None or be_raw is None):
        reject = "MISSING_INPUT"
    elif needs_base and (base_start is None or base_end is None):
        reject = "BAD_DATE"
    elif needs_dates and (start < cfg.data_start or end > cfg.data_end):
        reject = "DATE_OUT_OF_RANGE"
    elif needs_base and (base_start < cfg.data_start or base_end > cfg.data_end):
        reject = "DATE_OUT_OF_RANGE"
    elif needs_dates and start > end:
        reject = "START_AFTER_END"
    elif needs_base and base_start > base_end:
        reject = "START_AFTER_END"
    elif tool in ("period_variance", "return_risk", "compare_groups") and dim not in ("country", "category", "store"):
        reject = "BAD_DIMENSION"
    elif tool in ("kpi_summary", "sales_trend", "return_risk", "investigate_change") and country_raw and country is None:
        reject = "UNKNOWN_COUNTRY"
    elif tool in ("sales_trend", "investigate_change") and category_raw and category is None:
        reject = "UNKNOWN_CATEGORY"
    elif tool == "compare_groups" and (ga_raw is None or gb_raw is None):
        reject = "MISSING_INPUT"
    elif tool == "compare_groups" and (ga is None or gb is None):
        reject = "UNKNOWN_GROUP"
    elif tool == "ask_data" and sql_raw is None:
        reject = "MISSING_INPUT"
    elif tool == "ask_data":
        reject = check_sql(sql_raw) or unknown_names_in_sql(sql_raw, cfg)

    # Keep only the inputs the chosen tool really uses, like Week 5.
    if needs_dates:
        p.p_start, p.p_end = start, end
    if tool in ("kpi_summary", "sales_trend", "return_risk", "investigate_change"):
        p.p_country = country
    if tool in ("sales_trend", "investigate_change"):
        p.p_category = category
    if tool in ("period_variance", "return_risk", "compare_groups"):
        p.p_dimension = dim
    if needs_base:
        p.p_base_start, p.p_base_end = base_start, base_end
    if tool == "compare_groups":
        p.p_group_a, p.p_group_b = ga, gb
    if tool == "ask_data":
        p.p_sql = sql_raw
    p.reject_reason = reject
    p.status = "REJECTED" if reject else "VALID"
    return p


# =====================================================================================
# STAGE 4.  Act.  Run the approved tool, or the checked query. Save the rows as evidence.
# =====================================================================================

@dataclass
class StepResult:
    step: int
    tool: str
    inputs: dict
    rows: list
    ok: bool = True
    error: str = ""

    @property
    def inputs_json(self):
        return to_json(self.inputs)

    @property
    def output_json(self):
        if not self.ok:
            return to_json([{"query_error": self.error}])
        return to_json(self.rows)


def tool_sql(plan):
    """The SQL for one approved plan. Every value here was already checked by parse_plan."""
    t = plan.tool
    T = CATALOG + ".tools."
    if t == "kpi_summary":
        return ("SELECT * FROM " + T + "kpi_summary(" + lit(plan.p_start) + ", " + lit(plan.p_end) + ", " +
                lit(plan.p_country) + ") LIMIT 60",
                {"p_start": str(plan.p_start), "p_end": str(plan.p_end), "p_country": plan.p_country})
    if t == "sales_trend":
        return ("SELECT * FROM " + T + "sales_trend(" + lit(plan.p_start) + ", " + lit(plan.p_end) + ", " +
                lit(plan.p_country) + ", " + lit(plan.p_category) + ") LIMIT 60",
                {"p_start": str(plan.p_start), "p_end": str(plan.p_end),
                 "p_country": plan.p_country, "p_category": plan.p_category})
    if t == "period_variance":
        return ("SELECT * FROM " + T + "period_variance(" + lit(plan.p_start) + ", " + lit(plan.p_end) + ", " +
                lit(plan.p_base_start) + ", " + lit(plan.p_base_end) + ", " + lit(plan.p_dimension) + ") LIMIT 60",
                {"p_start": str(plan.p_start), "p_end": str(plan.p_end), "p_base_start": str(plan.p_base_start),
                 "p_base_end": str(plan.p_base_end), "p_dimension": plan.p_dimension})
    if t == "return_risk":
        return ("SELECT * FROM " + T + "return_risk(" + lit(plan.p_start) + ", " + lit(plan.p_end) + ", " +
                lit(plan.p_dimension) + ", " + lit(plan.p_country) + ") LIMIT 60",
                {"p_start": str(plan.p_start), "p_end": str(plan.p_end),
                 "p_dimension": plan.p_dimension, "p_country": plan.p_country})
    if t == "compare_groups":
        return ("SELECT * FROM " + T + "compare_groups(" + lit(plan.p_start) + ", " + lit(plan.p_end) + ", " +
                lit(plan.p_dimension) + ", " + lit(plan.p_group_a) + ", " + lit(plan.p_group_b) + ") LIMIT 60",
                {"p_start": str(plan.p_start), "p_end": str(plan.p_end), "p_dimension": plan.p_dimension,
                 "p_group_a": plan.p_group_a, "p_group_b": plan.p_group_b})
    if t == "investigate_change":
        return ("SELECT * FROM " + T + "investigate_change(" + lit(plan.p_start) + ", " + lit(plan.p_end) + ", " +
                lit(plan.p_base_start) + ", " + lit(plan.p_base_end) + ", " + lit(plan.p_country) + ", " +
                lit(plan.p_category) + ") LIMIT 60",
                {"p_start": str(plan.p_start), "p_end": str(plan.p_end), "p_base_start": str(plan.p_base_start),
                 "p_base_end": str(plan.p_base_end), "p_country": plan.p_country, "p_category": plan.p_category})
    if t == "data_health":
        return "SELECT * FROM " + T + "data_health() LIMIT 60", {}
    if t == "ask_data":
        return "SELECT * FROM (" + plan.p_sql + ") LIMIT 60", {"sql": plan.p_sql}
    raise ValueError("No SQL for tool " + str(t))


def act(backend, plan):
    """Run one valid plan. If the query fails, the step is recorded with zero rows and the run goes on."""
    sql, inputs = tool_sql(plan)
    try:
        rows = backend.query(sql)
        return StepResult(plan.step, plan.tool, inputs, rows[:60])
    except Exception as e:
        return StepResult(plan.step, plan.tool, inputs, [], ok=False, error=str(e)[:300])


def history_text(steps):
    """What the planner and the writer are shown: every step, its inputs and its rows."""
    return "\n".join("STEP " + str(s.step) + " | tool: " + s.tool + " | inputs: " + s.inputs_json +
                     " | rows: " + str(len(s.rows)) + "\n" + s.output_json[:20000] for s in steps)


# =====================================================================================
# STAGE 4b.  Explain and reconcile.  Two jobs that Week 5 did not do.
# =====================================================================================

def explain_kpis(question, steps, cfg):
    """Pick the agreed KPI definitions that matter for this answer: KPIs in the evidence, or named in the question."""
    names = set()
    for s in steps:
        for row in s.rows:
            if row.get("kpi_name") in cfg.kpi_contract:
                names.add(row["kpi_name"])
            if row.get("metric") in cfg.kpi_contract:
                names.add(row["metric"])
    low = question.lower()
    for k in cfg.kpi_contract:
        if k.replace("_", " ") in low:
            names.add(k)
    # Column names in tool output also point at KPIs, for example current_net_sales or approved_refunds.
    cols = {c for s in steps for r in s.rows for c in r.keys()}
    for k in cfg.kpi_contract:
        if k in cols or ("current_" + k) in cols:
            names.add(k)
    return {k: cfg.kpi_contract[k] for k in sorted(names)}


def definitions_text(kpis):
    if not kpis:
        return "No KPI definition applies to this question."
    return "\n".join("- " + k + ": " + v["plain_definition"] + ". Calculation: " + v["calculation"] + ". Source: " +
                     v["calculated_from"] for k, v in kpis.items())


def reconcile(steps, cfg):
    """Compare KPI figures with the Finance-approved totals.
    Only kpi_summary figures are compared, and only when the period is one Finance signed.
    Returns a list of {'kpi_name','slice','kpi_value','approved_value','status'}."""
    out = []
    for s in steps:
        if s.tool != "kpi_summary" or not s.ok:
            continue
        start, end = _date(s.inputs.get("p_start")), _date(s.inputs.get("p_end"))
        country = s.inputs.get("p_country")
        if start is None or end is None:
            continue
        whole = (start == cfg.approved_start and end == cfg.approved_end)
        one_year = (start.month == 1 and start.day == 1 and end == dt.date(start.year, 12, 31)
                    and cfg.approved_start <= start and end <= cfg.approved_end)
        if whole and not country:
            slice_type, slice_value = "all", "all"
        elif whole and country:
            slice_type, slice_value = "country", country
        elif one_year and not country:
            slice_type, slice_value = "year", str(start.year)
        else:
            slice_type = None
        for row in s.rows:
            name = row.get("kpi_name")
            value = row.get("kpi_value")
            if name is None or value is None:
                continue
            match = None
            if slice_type:
                match = next((a for a in cfg.approved if a["kpi_name"] == name and a["slice_type"] == slice_type
                              and a["slice_value"] == slice_value), None)
            if match is None:
                status, approved = "NO_APPROVED_TOTAL", None
            else:
                approved = float(match["approved_value"])
                status = "MATCHES_APPROVED" if abs(float(value) - approved) <= float(match["tolerance"]) \
                    else "DIFFERS_FROM_APPROVED"
            out.append({"kpi_name": name,
                        "slice": (slice_type + ":" + slice_value) if slice_type else "not an approved slice",
                        "kpi_value": float(value), "approved_value": approved, "status": status})
    return out


def reconciliation_text(recs):
    if not recs:
        return "No KPI figure was compared, because no kpi_summary step ran."
    lines = []
    for r in recs:
        line = "- " + r["kpi_name"] + " (" + r["slice"] + "): " + r["status"]
        if r["approved_value"] is not None:
            line += ". Agent figure " + format(r["kpi_value"], "f").rstrip("0").rstrip(".") + \
                    ", Finance approved " + format(r["approved_value"], "f").rstrip("0").rstrip(".")
        lines.append(line)
    return "\n".join(lines)


# =====================================================================================
# STAGE 5.  Write.  The brain turns the evidence into words.
# =====================================================================================

def build_writer_prompt(cfg, question, steps, kpis, recs):
    roles = "\n".join("- " + r["role_name"] + ": " + r["responsibility"] for r in cfg.roles)
    text = cfg.writer_text
    for blank, value in [("<<evidence>>", history_text(steps)), ("<<definitions>>", definitions_text(kpis)),
                         ("<<reconciliation>>", reconciliation_text(recs)), ("<<roles>>", roles),
                         ("<<question>>", question)]:
        text = text.replace(blank, value)
    return text


@dataclass
class Draft:
    parsed: bool
    headline: str = None
    findings: list = field(default_factory=list)
    kpi_notes: str = ""
    rec: dict = field(default_factory=dict)
    confidence: str = None
    caveats: str = None
    raw: str = ""


def parse_answer(raw):
    d = Draft(parsed=False, raw=raw or "")
    m = re.search(r"(?s)(\{.*\})", raw or "")
    if not m:
        return d
    try:
        x = json.loads(m.group(1))
    except ValueError:
        return d
    if not isinstance(x, dict) or not x.get("headline"):
        return d
    d.parsed = True
    d.headline = str(x.get("headline"))
    f = x.get("findings") or []
    d.findings = [str(i) for i in f] if isinstance(f, list) else [str(f)]
    d.kpi_notes = str(x.get("kpi_notes") or "")
    r = x.get("recommendation")
    if isinstance(r, str):                     # an old-style one-sentence recommendation is not accepted as structured
        r = {"action": r}
    d.rec = r if isinstance(r, dict) else {}
    d.confidence = None if x.get("confidence") is None else str(x.get("confidence"))
    d.caveats = None if x.get("caveats") is None else str(x.get("caveats"))
    return d


# =====================================================================================
# STAGE 6.  Verify.  Numbers must come from the evidence. The recommendation must be complete and honest.
# =====================================================================================

def answer_text_of(d):
    rec = d.rec or {}
    parts = [d.headline, " ".join(d.findings), d.kpi_notes, rec.get("action"), rec.get("expected_impact"), d.caveats]
    return " ".join(str(p) for p in parts if p)


def unverified_numbers(answer_text, evidence_text):
    """Numbers in the answer that cannot be found in the evidence. A percentage form (x100) is accepted."""
    evid = [v for _, v in numbers_in(evidence_text)]
    bad = []
    for txt, val in numbers_in(answer_text):
        if not any(abs(e - val) <= 0.0051 or abs(e * 100 - val) <= 0.0051 for e in evid):
            bad.append(txt)
    return bad


def check_recommendation(rec, cfg, steps):
    """Returns (ok, problems). A 'No action needed' recommendation is fine when its other fields are empty."""
    problems = []
    action = str(rec.get("action") or "").strip()
    if not action:
        return False, ["no action"]
    if action.lower().rstrip(".") == "no action needed":
        return True, []
    allowed = [r["role_name"] for r in cfg.roles]
    if rec.get("owner_role") not in allowed:
        problems.append("owner is not on the list")
    if str(rec.get("priority") or "").lower() not in PRIORITIES:
        problems.append("priority must be high, medium or low")
    if not str(rec.get("expected_impact") or "").strip():
        problems.append("no expected impact")
    ev = rec.get("evidence_steps")
    with_rows = {s.step for s in steps if s.rows}
    if (not isinstance(ev, list)) or not ev or not all(isinstance(i, int) and i in with_rows for i in ev):
        problems.append("evidence steps missing or not real")
    if re.search(r"\b(is|was|been|already|now)\s+approved\b", action + " " + str(rec.get("expected_impact") or ""),
                 re.IGNORECASE):
        problems.append("claims approval")
    return (not problems), problems


# =====================================================================================
# The result of one question, and the agent that produces it
# =====================================================================================

@dataclass
class Result:
    run_id: str
    question_id: str
    question: str
    final_status: str
    reason_code: str = None
    headline: str = None
    findings: list = field(default_factory=list)
    kpi_notes: str = ""
    recommendation: dict = field(default_factory=dict)
    confidence: str = None
    caveats: str = None
    approval_status: str = "NOT_APPLICABLE"
    steps: list = field(default_factory=list)
    plans: list = field(default_factory=list)
    reconciliation: list = field(default_factory=list)
    unverified: list = field(default_factory=list)
    checks: list = field(default_factory=list)
    answer_text: str = ""


class Agent:
    """Usage in a notebook:
        agent = Agent(SparkBackend(spark))
        result = agent.ask("Why did net sales change in 2025?")
    """

    def __init__(self, backend, brain=None, max_steps=MAX_STEPS_DEFAULT, config_ttl_seconds=600, gate_ttl_seconds=300):
        self.backend = backend
        self.brain = brain or SqlBrain(backend)
        self.max_steps = max_steps
        self.config_ttl = config_ttl_seconds
        self.gate_ttl = gate_ttl_seconds
        self._cfg = None
        self._gate = None
        self._gate_time = 0.0
        self._gated_runs = set()

    # ---- configuration and data validation are cached for a few minutes -----------------
    def config(self, refresh=False):
        if refresh or self._cfg is None or time.time() - self._cfg.loaded_at > self.config_ttl:
            self._cfg = load_config(self.backend)
        return self._cfg

    def validation(self, refresh=False):
        if refresh or self._gate is None or time.time() - self._gate_time > self.gate_ttl:
            self._gate = validate_data(self.backend, self.config())
            self._gate_time = time.time()
        return self._gate

    def new_run_id(self, prefix="py"):
        return prefix + "_" + dt.datetime.now().strftime("%Y%m%d_%H%M%S") + "_" + uuid.uuid4().hex[:4]

    # ---- one question, start to finish ---------------------------------------------------
    def ask(self, question, question_id=None, run_id=None, save=True):
        cfg = self.config()
        run_id = run_id or self.new_run_id()
        qid = question_id or ("Q_" + uuid.uuid4().hex[:6])
        question = question.strip()
        res = Result(run_id=run_id, question_id=qid, question=question, final_status="REFUSED_PLAN")

        # Stage 1: screen
        passed, code = screen(question, cfg)
        screen_row = (passed, code)
        if not passed:
            res.final_status, res.reason_code = "BLOCKED_INPUT", code
            return self._finish(res, cfg, screen_row, None, save)

        # Stage 2: validate the data
        gate = self.validation()
        res.checks = list(gate.checks)
        if not gate.ok:
            res.final_status, res.reason_code = "BLOCKED_DATA", "DATA_UNHEALTHY"
            return self._finish(res, cfg, screen_row, gate, save)

        # Stages 3 and 4: plan, check, act, look again
        for step_no in range(1, self.max_steps + 1):
            if step_no > 1 and not (res.steps and res.steps[-1].rows):
                break
            raw = self.brain.ask(build_planner_prompt(cfg, history_text(res.steps), question))
            plan = parse_plan(raw, step_no, cfg)
            res.plans.append(plan)
            if plan.status != "VALID":
                break
            res.steps.append(act(self.backend, plan))

        first_plan = res.plans[0] if res.plans else None
        if first_plan is None or first_plan.status != "VALID":
            res.final_status = "REFUSED_PLAN"
            res.reason_code = (first_plan.reject_reason if first_plan else None) or "PLAN_NOT_JSON"
            return self._finish(res, cfg, screen_row, gate, save)
        if not res.steps or not res.steps[0].rows:
            res.final_status, res.reason_code = "NO_DATA", "EMPTY_RESULT"
            return self._finish(res, cfg, screen_row, gate, save)

        # Stage 4b: explain and reconcile (plain code, no brain)
        kpis = explain_kpis(question, res.steps, cfg)
        res.reconciliation = reconcile(res.steps, cfg)

        # Stage 5: write
        raw = self.brain.ask(build_writer_prompt(cfg, question, res.steps, kpis, res.reconciliation))
        draft = parse_answer(raw)
        res.answer_text = answer_text_of(draft) if draft.parsed else ""
        if not draft.parsed:
            res.final_status, res.reason_code = "NEEDS_REVIEW", "ANSWER_NOT_JSON"
            res.approval_status = "PENDING_HUMAN_APPROVAL"
            return self._finish(res, cfg, screen_row, gate, save, draft=draft)

        # Stage 6: verify
        evidence = question + " " + " ".join(s.inputs_json + " " + s.output_json for s in res.steps) + \
            " " + reconciliation_text(res.reconciliation)
        res.unverified = unverified_numbers(res.answer_text, evidence)
        rec_ok, _problems = check_recommendation(draft.rec, cfg, res.steps)
        differs = any(r["status"] == "DIFFERS_FROM_APPROVED" for r in res.reconciliation)

        res.final_status = "ANSWERED"
        res.reason_code = None
        if res.unverified:
            res.final_status, res.reason_code = "NEEDS_REVIEW", "UNVERIFIED_NUMBERS"
        elif differs:
            res.final_status, res.reason_code = "NEEDS_REVIEW", "RECONCILIATION_FAILED"
        elif not rec_ok:
            res.final_status, res.reason_code = "NEEDS_REVIEW", "BAD_RECOMMENDATION"
        res.approval_status = "PENDING_HUMAN_APPROVAL"
        res.headline, res.findings, res.kpi_notes = draft.headline, draft.findings, draft.kpi_notes
        res.recommendation, res.confidence, res.caveats = draft.rec, draft.confidence, draft.caveats
        return self._finish(res, cfg, screen_row, gate, save, draft=draft, rec_ok=rec_ok)

    def ask_many(self, questions, save=True, prefix="py"):
        """questions is a list of (question_id, question_text). All share one run id."""
        run_id = self.new_run_id(prefix)
        return [self.ask(text, question_id=qid, run_id=run_id, save=save) for qid, text in questions]

    # ---- Stage 7: record ----------------------------------------------------------------
    def _finish(self, res, cfg, screen_row, gate, save, draft=None, rec_ok=None):
        if res.headline is None:
            res.headline = cfg.messages.get(res.reason_code, "")
            res.answer_text = res.answer_text or res.headline
        if save:
            self._record(res, cfg, screen_row, gate, draft, rec_ok)
        return res

    def _record(self, res, cfg, screen_row, gate, draft, rec_ok):
        b, r = self.backend, res
        base = {"run_id": r.run_id, "qid": r.question_id}
        T = CATALOG + ".agent."

        b.execute(
            "INSERT INTO " + T + "screen_results SELECT :run_id, :qid, CAST(:passed AS BOOLEAN), NULLIF(:code, '')",
            {**base, "passed": "true" if screen_row[0] else "false", "code": screen_row[1] or ""})

        # The gate is logged once per run, as step 0, the same as Week 5. Its checks go in validation_log as (run).
        if gate is not None and r.run_id not in self._gated_runs:
            self._gated_runs.add(r.run_id)
            b.execute(
                "INSERT INTO " + T + "tool_calls SELECT :run_id, '(gate)', 0, 'data_health', '{}', "
                "CAST(:n AS BIGINT), :out, current_timestamp()",
                {"run_id": r.run_id, "n": str(len(gate.health_rows)), "out": to_json(gate.health_rows)})
            for c in gate.checks:
                b.execute("INSERT INTO " + T + "validation_log SELECT :run_id, '(run)', :name, :status, :detail, current_timestamp()",
                          {"run_id": r.run_id, "name": c["check_name"], "status": c["status"], "detail": c["detail"]})

        for p in r.plans:
            b.execute(
                "INSERT INTO " + T + "plans SELECT :run_id, :qid, CAST(:step AS INT), :raw, :pj, :tool, "
                "CAST(NULLIF(:ps, '') AS DATE), CAST(NULLIF(:pe, '') AS DATE), NULLIF(:pc, ''), NULLIF(:pcat, ''), "
                "NULLIF(:pd, ''), CAST(NULLIF(:pbs, '') AS DATE), CAST(NULLIF(:pbe, '') AS DATE), NULLIF(:ga, ''), "
                "NULLIF(:gb, ''), NULLIF(:psql, ''), :reason, :status, NULLIF(:rej, ''), current_timestamp()",
                {**base, "step": str(p.step), "raw": p.raw_response, "pj": p.plan_json, "tool": p.tool or "",
                 "ps": str(p.p_start or ""), "pe": str(p.p_end or ""), "pc": p.p_country or "",
                 "pcat": p.p_category or "", "pd": p.p_dimension or "", "pbs": str(p.p_base_start or ""),
                 "pbe": str(p.p_base_end or ""), "ga": p.p_group_a or "", "gb": p.p_group_b or "",
                 "psql": p.p_sql or "", "reason": p.reason or "", "status": p.status, "rej": p.reject_reason or ""})

        for s in r.steps:
            b.execute(
                "INSERT INTO " + T + "tool_calls SELECT :run_id, :qid, CAST(:step AS INT), :tool, :inp, "
                "CAST(:n AS BIGINT), :out, current_timestamp()",
                {**base, "step": str(s.step), "tool": s.tool, "inp": s.inputs_json, "n": str(len(s.rows)),
                 "out": s.output_json})

        for rc in r.reconciliation:
            b.execute("INSERT INTO " + T + "validation_log SELECT :run_id, :qid, :name, :status, :detail, current_timestamp()",
                      {**base, "name": "reconcile:" + rc["kpi_name"],
                       "status": {"MATCHES_APPROVED": "PASS", "DIFFERS_FROM_APPROVED": "FAIL"}.get(rc["status"], "SKIPPED"),
                       "detail": rc["slice"] + " | " + rc["status"]})

        action = str((r.recommendation or {}).get("action") or "")
        if draft is not None and draft.parsed:
            b.execute(
                "INSERT INTO " + T + "answers SELECT :run_id, :qid, :raw, :headline, from_json(:findings, 'ARRAY<STRING>'), "
                ":rec, :conf, :cav, :text, from_json(:unv, 'ARRAY<STRING>'), CAST(:ok AS BOOLEAN), current_timestamp()",
                {**base, "raw": draft.raw, "headline": draft.headline, "findings": json.dumps(draft.findings),
                 "rec": action, "conf": draft.confidence or "", "cav": draft.caveats or "", "text": r.answer_text,
                 "unv": json.dumps(r.unverified), "ok": "true" if not r.unverified else "false"})
            rec = r.recommendation or {}
            steps_ok = [i for i in (rec.get("evidence_steps") or []) if isinstance(i, int)]
            b.execute(
                "INSERT INTO " + T + "recommendations SELECT :run_id, :qid, :action, NULLIF(:owner, ''), NULLIF(:prio, ''), "
                "NULLIF(:impact, ''), from_json(:steps, 'ARRAY<INT>'), :kpi, CAST(:ok AS BOOLEAN), current_timestamp()",
                {**base, "action": action, "owner": str(rec.get("owner_role") or ""),
                 "prio": str(rec.get("priority") or ""), "impact": str(rec.get("expected_impact") or ""),
                 "steps": json.dumps(steps_ok), "kpi": r.kpi_notes, "ok": "true" if rec_ok else "false"})

        first = r.steps[0] if r.steps else None
        tools_used = " > ".join(s.tool for s in r.steps) if r.steps else (r.plans[0].tool if r.plans and r.plans[0].tool else "")
        b.execute(
            "INSERT INTO " + T + "runs SELECT :run_id, :qid, :question, :status, NULLIF(:code, ''), NULLIF(:tool, ''), "
            "NULLIF(:inp, ''), CAST(NULLIF(:n, '') AS BIGINT), :headline, from_json(:findings, 'ARRAY<STRING>'), :rec, "
            "NULLIF(:conf, ''), NULLIF(:cav, ''), :text, :approval, current_timestamp()",
            {**base, "question": r.question, "status": r.final_status, "code": r.reason_code or "", "tool": tools_used,
             "inp": first.inputs_json if first else "", "n": str(len(first.rows)) if first else "",
             "headline": r.headline or "", "findings": json.dumps(r.findings), "rec": action,
             "conf": r.confidence or "", "cav": r.caveats or "", "text": r.answer_text or r.headline or "",
             "approval": r.approval_status})

    # ---- the human decision --------------------------------------------------------------
    def record_decision(self, run_id, question_id, decision, reviewer, note=""):
        """A person approves or rejects. decision is APPROVED or REJECTED.
        A rejection always needs a note. An answer that ended NEEDS_REVIEW also needs a note to be approved."""
        decision = decision.strip().upper()
        if decision not in ("APPROVED", "REJECTED"):
            raise ValueError("decision must be APPROVED or REJECTED")
        rows = self.backend.query(
            "SELECT final_status, approval_status FROM " + CATALOG + ".agent.runs WHERE run_id = :r AND question_id = :q",
            {"r": run_id, "q": question_id})
        if not rows:
            raise ValueError("No such answer: " + run_id + " / " + question_id)
        if rows[0]["approval_status"] != "PENDING_HUMAN_APPROVAL":
            raise ValueError("This answer is not waiting for approval. Its status is " + str(rows[0]["approval_status"]))
        note = (note or "").strip()
        if decision == "REJECTED" and not note:
            raise ValueError("A rejection needs a note that says why.")
        if decision == "APPROVED" and rows[0]["final_status"] == "NEEDS_REVIEW" and not note:
            raise ValueError("This answer needs review. Write a note that says what you checked.")
        self.backend.execute(
            "INSERT INTO " + CATALOG + ".agent.approvals SELECT :id, :r, :q, :d, :who, :note, current_timestamp()",
            {"id": uuid.uuid4().hex, "r": run_id, "q": question_id, "d": decision, "who": reviewer, "note": note})
        self.backend.execute(
            "UPDATE " + CATALOG + ".agent.runs SET approval_status = :d WHERE run_id = :r AND question_id = :q",
            {"d": decision, "r": run_id, "q": question_id})
        return decision


def self_check(agent):
    """Four quick tests of everything the app needs. Returns a list of (name, ok, detail).
    Use it first when something does not work after deployment."""
    out = []
    def step(name, fn):
        try:
            out.append((name, True, str(fn())))
        except Exception as e:
            out.append((name, False, str(e)[:300]))
    b = agent.backend
    step("Read the catalog (data window and tools)", lambda: (lambda c: str(c.data_start) + " to " + str(c.data_end) +
         ", " + str(len(c.tools)) + " tools")(agent.config(refresh=True)))
    step("Run an approved tool (data_health)", lambda: str(len(b.query("SELECT * FROM " + CATALOG + ".tools.data_health()"))) + " tables checked")
    step("Reach the brain (ask_llm)", lambda: (SqlBrain(b).ask("Reply with the single word: ready") or (_ for _ in ()).throw(RuntimeError("the brain returned nothing")))[:60])
    def write_test():
        b.execute("INSERT INTO " + CATALOG + ".agent.validation_log SELECT 'selfcheck', '(run)', 'self_check', 'PASS', "
                  "'write test', current_timestamp()")
        b.execute("DELETE FROM " + CATALOG + ".agent.validation_log WHERE run_id = 'selfcheck'")
        return "wrote and removed a test row"
    step("Write to the agent tables", write_test)
    return out


def run_acceptance(agent, save=True):
    """Ask every question in agent.acceptance_set in one run (run id starts with acc_). Then score it with notebook 12."""
    rows = agent.backend.query("SELECT question_id, question_text FROM " + CATALOG +
                               ".agent.acceptance_set ORDER BY question_id")
    return agent.ask_many([(r["question_id"], r["question_text"]) for r in rows], save=save, prefix="acc")


def record_review(backend, run_id, question_id, reviewer, verdict, note=""):
    """A person's verdict on one acceptance answer: CORRECT, PARTLY or WRONG. PARTLY and WRONG need a note."""
    verdict = verdict.strip().upper()
    if verdict not in ("CORRECT", "PARTLY", "WRONG"):
        raise ValueError("verdict must be CORRECT, PARTLY or WRONG")
    note = (note or "").strip()
    if verdict != "CORRECT" and not note:
        raise ValueError("PARTLY and WRONG need a note that says what is wrong.")
    backend.execute(
        "INSERT INTO " + CATALOG + ".agent.acceptance_review SELECT :r, :q, :who, :v, :note, current_timestamp()",
        {"r": run_id, "q": question_id, "who": reviewer, "v": verdict, "note": note})
    return verdict


def show(result):
    """Print an answer the way a manager would read it. For notebooks."""
    r = result
    print("QUESTION  :", r.question)
    print("STATUS    :", r.final_status, ("(" + r.reason_code + ")") if r.reason_code else "")
    print("ANSWER    :", r.headline)
    for f in r.findings:
        print("  -", f)
    if r.kpi_notes:
        print("KPI NOTE  :", r.kpi_notes)
    rec = r.recommendation or {}
    if rec:
        print("ACTION    :", rec.get("action"))
        print("OWNER     :", rec.get("owner_role"), "| PRIORITY:", rec.get("priority"))
        print("IMPACT    :", rec.get("expected_impact"))
        print("EVIDENCE  : steps", rec.get("evidence_steps"))
    if r.reconciliation:
        print("RECONCILE :", ", ".join(x["kpi_name"] + "=" + x["status"] for x in r.reconciliation))
    if r.caveats:
        print("CAVEATS   :", r.caveats)
    print("TOOLS     :", " > ".join(s.tool for s in r.steps) or "(none ran)")
    print("APPROVAL  :", r.approval_status)
