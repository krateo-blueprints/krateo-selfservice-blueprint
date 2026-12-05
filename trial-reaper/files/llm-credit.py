#!/usr/bin/env python3
"""USD LLM credit state, computed by trial-reaper.sh on every pass.

  llm-credit.py reconcile TMPDIR   one pass: read spend, decide, write krateo-system/llm-credit-state

The reaper's own loop decides WHO is a tenant, WHICH plan it is on and WHEN it signed up (the
plan chain llm.krateo.io/plan > tenant-plans > tenant-onboarding default-llm-plan > trial, the
namespace creationTimestamp): it writes one row per qualifying namespace to TMPDIR/credit-in.json.
Nothing here re-derives them.

This script never touches a key Secret. The state ConfigMap is the single source of truth: the
selfservice chart reads it (lookup) and adds suspended / suspended_until to the gateway key's
metadata, and the gateway refuses a key that carries `suspended`. Restoring access is writing
state `active`; the composition re-renders the key without the field.

  trial     credits.trialUsd, LIFETIME: spend since the namespace was created.
  standard  credits.standardMonthlyUsd per ANNIVERSARY window: the window starts on the signup day
            of the month (clamped to the month's last day) and ends on the next one. An upgrade
            starts a fresh window (spend before the upgrade is not carried).
  other     not metered: no entry (a tenant that was suspended and moved to such a plan is active).

Spend = the gateway access log in ClickHouse (otel_logs, ScopeName agentgateway.access,
LogAttributes['tenant'] = the key's metadata.tenant = the SelfserviceKrateo spec.instanceName,
LogAttributes['cost_usd']), read with readonly=2 over a bounded time range.

FAIL CLOSED ON UNKNOWN. If spend cannot be read, nobody is suspended and nobody is restored: the
entry stays as it is, the failure is logged and a Kubernetes Event is written.

State: ConfigMap CREDIT_NS/llm-credit-state, one key per tenant NAMESPACE (the tenant) holding JSON:
  plan, planSince, state (active|suspended), reason (trial_exhausted|monthly_limit, only when
  suspended), since, windowStart, windowEnd (null for trial), suspendedUntil (RFC 3339, only for
  monthly_limit: the window end), spentUsd, allowanceUsd, tenants[] (instanceNames), checkedAt.

Env: CREDIT_NS, DRY (1 = no write at all), KUBECONFIG, CREDIT_NOW (ISO UTC, test clock),
CREDIT_TRIAL_USD, CREDIT_STANDARD_MONTHLY_USD, CLICKHOUSE_URL, CLICKHOUSE_TABLE,
CLICKHOUSE_TIMEOUT, CLICKHOUSE_USER / CLICKHOUSE_PASSWORD (from a Secret, never printed).
"""
import calendar
import datetime as dt
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

UTC = dt.timezone.utc
STATE_CM = "llm-credit-state"
DNS_LABEL = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")
TABLE_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$")


class Unavailable(Exception):
    """Spend could not be read: the caller must change nothing."""


# --- window math (pure) ------------------------------------------------------------------------

def parse_ts(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(UTC)


def iso(t):
    return t.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def add_months(start, n):
    """start + n calendar months, the day clamped to the target month's last day. Always
    computed from the ORIGINAL day, so Jan 31 -> Feb 28/29 -> Mar 31 (never drifts to the 28th)."""
    y, m = divmod(start.year * 12 + (start.month - 1) + n, 12)
    day = min(start.day, calendar.monthrange(y, m + 1)[1])
    return start.replace(year=y, month=m + 1, day=day)


def anniversary_window(signup, now):
    """The [start, end) window of the signup-day anniversary month that contains `now`."""
    if now < signup:
        return signup, add_months(signup, 1)
    n = (now.year - signup.year) * 12 + (now.month - signup.month)
    if add_months(signup, n) > now:
        n -= 1
    return add_months(signup, n), add_months(signup, n + 1)


def window_for(plan, signup, now, plan_since):
    """(start, end or None) of the window the allowance of `plan` is counted over."""
    if plan == "trial":
        return signup, None
    start, end = anniversary_window(signup, now)
    if plan_since and plan_since > start:
        start = plan_since  # an upgrade starts a fresh window: earlier spend is not carried
    return start, end


# --- spend (ClickHouse, read only) -------------------------------------------------------------

def clickhouse_spend(tenants, since, until, env=os.environ):
    """(requests, priced, usd) of the gateway access rows of `tenants` in [since, until]."""
    for t in tenants:
        if not DNS_LABEL.match(t):
            raise Unavailable("tenant %r is not a DNS label, refusing to put it in a query" % t)
    table = env.get("CLICKHOUSE_TABLE", "default.otel_logs")
    if not TABLE_RE.match(table):
        raise Unavailable("CLICKHOUSE_TABLE %r is not a table name" % table)
    url = env.get("CLICKHOUSE_URL", "")
    if not url:
        raise Unavailable("CLICKHOUSE_URL is not set")
    sql = (
        "SELECT count() AS requests, "
        "countIf(mapContains(LogAttributes, 'cost_usd')) AS priced, "
        "sum(toFloat64OrZero(LogAttributes['cost_usd'])) AS usd "
        "FROM " + table + " "
        "WHERE Timestamp >= {since:DateTime64(3, 'UTC')} AND Timestamp <= {until:DateTime64(3, 'UTC')} "
        "AND ScopeName = 'agentgateway.access' "
        "AND LogAttributes['tenant'] IN {tenants:Array(String)}"
    )
    q = urllib.parse.urlencode({
        "readonly": "2",
        "max_execution_time": env.get("CLICKHOUSE_TIMEOUT", "20"),
        "default_format": "JSONEachRow",
        "param_since": since.strftime("%Y-%m-%d %H:%M:%S"),
        "param_until": until.strftime("%Y-%m-%d %H:%M:%S"),
        "param_tenants": "[" + ",".join("'%s'" % t for t in tenants) + "]",
    })
    req = urllib.request.Request(url.rstrip("/") + "/?" + q, data=sql.encode(), method="POST")
    if env.get("CLICKHOUSE_USER"):
        req.add_header("X-ClickHouse-User", env["CLICKHOUSE_USER"])
        req.add_header("X-ClickHouse-Key", env.get("CLICKHOUSE_PASSWORD", ""))
    try:
        with urllib.request.urlopen(req, timeout=float(env.get("CLICKHOUSE_TIMEOUT", "20")) + 5) as r:
            body = r.read().decode()
    except urllib.error.HTTPError as e:
        raise Unavailable("ClickHouse answered HTTP %d" % e.code)  # the body may echo the query: not logged
    except Exception as e:  # connection refused, timeout, DNS
        raise Unavailable("ClickHouse unreachable: %s" % type(e).__name__)
    lines = [ln for ln in body.splitlines() if ln.strip()]
    if len(lines) != 1:
        raise Unavailable("ClickHouse returned %d rows, expected 1" % len(lines))
    try:
        row = json.loads(lines[0])
        return int(row["requests"]), int(row["priced"]), float(row["usd"])
    except (ValueError, KeyError, TypeError):
        raise Unavailable("ClickHouse returned an unreadable row")


# --- decision (pure given a spend function) ----------------------------------------------------

def evaluate(row, prior, now, allowance, spend):
    """The new state entry for one namespace, or None when its plan is not metered.
    `spend(tenants, since, until) -> (requests, priced, usd)`; raises Unavailable."""
    plan = row["plan"]
    amount = allowance.get(plan)
    if amount is None:
        return None
    prior = prior or {}
    if prior and prior.get("plan") == plan:
        plan_since = prior.get("planSince")
    elif prior:
        plan_since = iso(now)  # the plan changed: a fresh window starts now
    else:
        plan_since = None
    start, end = window_for(plan, parse_ts(row["created"]), now, parse_ts(plan_since) if plan_since else None)
    requests, priced, usd = spend(row["tenants"], start, now)
    suspended = usd >= amount
    state = "suspended" if suspended else "active"
    same = (prior.get("state") == state and prior.get("plan") == plan
            and prior.get("windowStart") == iso(start))
    ent = {
        "plan": plan, "planSince": plan_since, "state": state,
        "since": prior["since"] if same else iso(now),
        "windowStart": iso(start), "windowEnd": iso(end) if end else None,
        "spentUsd": round(usd, 6), "allowanceUsd": amount,
        "tenants": row["tenants"], "checkedAt": iso(now),
        "_unpriced": requests - priced,
    }
    if suspended:
        ent["reason"] = "trial_exhausted" if plan == "trial" else "monthly_limit"
        if end:
            ent["suspendedUntil"] = iso(end)
    return ent


# --- kubernetes --------------------------------------------------------------------------------

def kubectl(*args, stdin=None):
    cmd = ["kubectl"] + (["--kubeconfig", os.environ["KUBECONFIG"]] if os.environ.get("KUBECONFIG") else [])
    return subprocess.run(cmd + list(args), capture_output=True, text=True, input=stdin)


def log(msg):
    print("[credit] " + msg, file=sys.stderr, flush=True)


def read_state(ns):
    """The state ConfigMap's data ({} when it does not exist), or None when it cannot be read."""
    r = kubectl("get", "configmap", STATE_CM, "-n", ns, "-o", "json")
    if r.returncode == 0:
        return json.loads(r.stdout).get("data") or {}
    if "NotFound" in r.stderr:
        return {}
    log("ERROR reading configmap %s/%s: %s" % (ns, STATE_CM, r.stderr.strip()))
    return None


def write_state(ns, data):
    cm = {"apiVersion": "v1", "kind": "ConfigMap",
          "metadata": {"name": STATE_CM, "namespace": ns,
                       "labels": {"app.kubernetes.io/managed-by": "trial-reaper"}},
          "data": data}
    r = kubectl("apply", "-f", "-", stdin=json.dumps(cm))
    if r.returncode != 0:
        log("ERROR writing configmap %s/%s: %s" % (ns, STATE_CM, r.stderr.strip()))
        return False
    return True


def event(ns, name, reason, message, warning, now):
    ev = {"apiVersion": "v1", "kind": "Event",
          "metadata": {"name": name, "namespace": ns},
          "involvedObject": {"apiVersion": "v1", "kind": "ConfigMap", "namespace": ns, "name": STATE_CM},
          "reason": reason, "message": message[:1000], "type": "Warning" if warning else "Normal",
          "source": {"component": "trial-reaper"}, "reportingComponent": "trial-reaper",
          "firstTimestamp": iso(now), "lastTimestamp": iso(now), "count": 1}
    r = kubectl("apply", "-f", "-", stdin=json.dumps(ev))
    if r.returncode != 0:
        log("WARN cannot write event %s: %s" % (reason, r.stderr.strip()))


# --- passes ------------------------------------------------------------------------------------

def config():
    env = os.environ
    return {
        "ns": env.get("CREDIT_NS", "krateo-system"),
        "dry": env.get("DRY", "1") == "1",
        "now": parse_ts(env["CREDIT_NOW"]) if env.get("CREDIT_NOW") else dt.datetime.now(UTC),
        "allowance": {"trial": float(env.get("CREDIT_TRIAL_USD", "7.5")),
                      "standard": float(env.get("CREDIT_STANDARD_MONTHLY_USD", "40"))},
    }


def strip(entry):
    return {k: v for k, v in entry.items() if not k.startswith("_")}


def reconcile(tmp, cfg=None, spend=None):
    cfg = cfg or config()
    spend = spend or clickhouse_spend
    ns, now, dry = cfg["ns"], cfg["now"], cfg["dry"]
    try:
        inp = json.load(open(os.path.join(tmp, "credit-in.json")))
    except (OSError, ValueError):
        log("no input from the reaper, nothing to do")
        return
    data = read_state(ns)
    if data is None:
        return  # cannot read the state: change nothing
    new = dict(data)
    unavailable = []
    for row in inp["rows"]:
        name = row["namespace"]
        try:
            prior = json.loads(data[name]) if name in data else None
        except ValueError:
            prior = None
        try:
            ent = evaluate(row, prior, now, cfg["allowance"], spend)
        except Unavailable as e:
            unavailable.append("ns/%s: %s" % (name, e))
            log("ns/%s: spend unknown (%s) -- state kept: %s" % (name, e, (prior or {}).get("state", "none")))
            continue
        if ent is None:
            if prior:
                log("ns/%s: plan %s is not metered; dropping its credit state" % (name, row["plan"]))
                new.pop(name, None)
                if prior.get("state") == "suspended" and not dry:
                    event(ns, "llm-credit-%s-restored-%d" % (name, now.timestamp()), "LLMCreditRestored",
                          "ns/%s moved to unmetered plan %s: LLM access resumes" % (name, row["plan"]), False, now)
            continue
        unpriced = ent.pop("_unpriced")
        was = (prior or {}).get("state")
        log("ns/%s: plan %s, spend %.4f of %.2f USD, window %s..%s -> %s%s" % (
            name, ent["plan"], ent["spentUsd"], ent["allowanceUsd"], ent["windowStart"],
            ent["windowEnd"] or "lifetime", ent["state"], " (DRY_RUN)" if dry else ""))
        if unpriced > 0:
            log("ns/%s: WARNING %d gateway request(s) carry no cost_usd: their spend is not counted" % (name, unpriced))
            if not dry:
                event(ns, "llm-credit-unpriced", "LLMCreditUnpricedUsage",
                      "ns/%s: %d gateway request(s) carry no cost_usd, so their spend cannot be counted" % (name, unpriced),
                      True, now)
        new[name] = json.dumps(ent, sort_keys=True)
        if dry:
            continue
        if ent["state"] == "suspended" and was != "suspended":
            log("ns/%s: SUSPENDED (%s)" % (name, ent["reason"]))
            event(ns, "llm-credit-%s-suspended-%d" % (name, now.timestamp()), "LLMCreditSuspended",
                  "ns/%s spent %.4f of %.2f USD (%s plan): LLM access suspended (%s) until %s" % (
                      name, ent["spentUsd"], ent["allowanceUsd"], ent["plan"], ent["reason"],
                      ent.get("suspendedUntil") or "the plan is upgraded"), True, now)
        elif ent["state"] == "active" and was == "suspended":
            log("ns/%s: RESTORED (%s, window %s)" % (name, ent["plan"], ent["windowStart"]))
            event(ns, "llm-credit-%s-restored-%d" % (name, now.timestamp()), "LLMCreditRestored",
                  "ns/%s is under its allowance again (%s plan, window %s): LLM access resumes" % (
                      name, ent["plan"], ent["windowStart"]), False, now)
    live = set(inp.get("namespaces", []))
    for gone_ns in [k for k in new if live and k not in live]:
        log("ns/%s: namespace is gone, dropping its credit state" % gone_ns)
        new.pop(gone_ns)
    if unavailable:
        log("WARNING: spend unreadable for %d namespace(s); nobody was suspended or restored for them" % len(unavailable))
        if not dry:
            event(ns, "llm-credit-spend-unavailable", "LLMCreditSpendUnavailable",
                  "cannot read LLM spend from ClickHouse, state kept: " + "; ".join(unavailable), True, now)
    if not dry and new != data:
        write_state(ns, new)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "reconcile":
        reconcile(sys.argv[2])
    else:
        sys.exit("usage: llm-credit.py reconcile TMPDIR")
