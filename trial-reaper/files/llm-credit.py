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

Spend = the USAGE LEDGER (showback), never the gateway log: otel_logs keeps 7 days, so a lifetime or a
monthly cap cannot be read from it. The gateway's LLM cost is written to showback as source `gateway`,
metric `llm_cost_usd` (quantity in USD), one record per (owner, 5-minute window), tenant = the OWNER, the
tenant user. The reaper reads `GET /v1/showback` (daily rollups), tenant = the owner, metric llm_cost_usd,
and sums `quantity`. The owner is the namespace label krateo.io/tenant-user, the same one the selfservice
chart renders as `owner` on the gateway key. Spend is per OWNER: a user with several namespaces or instances
has one balance per namespace entry, all computed from the same owner total.
Known limits, all documented in docs/llm-credits.md:
  * the ledger has day granularity: every window is whole UTC days, [first day, today] inclusive;
  * the rollups lag ingest by up to 5 minutes (refreshable view);
  * spend before the ledger existed is not counted;
  * showback's read API is unauthenticated today (a known follow-up).

FAIL CLOSED ON UNKNOWN. If spend cannot be read (showback unreachable, any non-200 answer, an unreadable body), nobody is suspended and nobody is restored: the
entry stays as it is, the failure is logged and a Kubernetes Event is written.

State: ConfigMap CREDIT_NS/llm-credit-state, one key per tenant NAMESPACE (the tenant) holding JSON:
  plan, planSince, owner, state (active|suspended), reason (trial_exhausted|monthly_limit, only when
  suspended), since, windowStart, windowEnd (null for trial), suspendedUntil (RFC 3339, only for
  monthly_limit: the window end), spentUsd, allowanceUsd, checkedAt.

Env: CREDIT_NS, DRY (1 = no write at all), KUBECONFIG, CREDIT_NOW (ISO UTC, test clock),
CREDIT_TRIAL_USD, CREDIT_STANDARD_MONTHLY_USD, SHOWBACK_URL, SHOWBACK_METRIC (default llm_cost_usd),
SHOWBACK_TIMEOUT (seconds).
"""
import calendar
import datetime as dt
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

UTC = dt.timezone.utc
STATE_CM = "llm-credit-state"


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


def day(t):
    """The UTC day t falls on, as midnight."""
    return t.astimezone(UTC).replace(hour=0, minute=0, second=0, microsecond=0)


def anniversary_window(signup, now):
    """The [start, end) window of the signup-day anniversary month that contains `now`, whole UTC
    days (the ledger's granularity): signed up on the 12th -> the 12th 00:00Z to the next 12th."""
    s = day(signup)
    if now < s:
        return s, add_months(s, 1)
    n = (now.year - s.year) * 12 + (now.month - s.month)
    if add_months(s, n) > now:
        n -= 1
    return add_months(s, n), add_months(s, n + 1)


def window_for(plan, signup, now, plan_since):
    """(start, end or None) of the window the allowance of `plan` is counted over, in whole UTC days."""
    if plan == "trial":
        return day(signup), None
    start, end = anniversary_window(signup, now)
    if plan_since:
        # An upgrade starts a fresh window: spend before it is not carried. The ledger counts whole
        # days, so the first day counted is the day AFTER the upgrade (the upgrade day mixes trial spend).
        first = day(plan_since) + dt.timedelta(days=1)
        if first > start:
            start = first
    return start, end


# --- spend (showback, read only) --------------------------------------------------------------

def showback_spend(owner, start, now, env=os.environ):
    """USD of `owner` in the ledger over the whole UTC days start..now inclusive. Raises Unavailable."""
    first, last = day(start), day(now) + dt.timedelta(days=1)  # the API's `to` is exclusive
    if first >= last:
        return 0.0
    url = env.get("SHOWBACK_URL", "")
    if not url:
        raise Unavailable("SHOWBACK_URL is not set")
    q = urllib.parse.urlencode({
        "tenant": owner, "metric": env.get("SHOWBACK_METRIC", "llm_cost_usd"), "granularity": "daily",
        "from": first.strftime("%Y-%m-%d"), "to": last.strftime("%Y-%m-%d"),
    })
    req = urllib.request.Request(url.rstrip("/") + "/v1/showback?" + q, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=float(env.get("SHOWBACK_TIMEOUT", "20"))) as r:
            body = r.read().decode()
    except urllib.error.HTTPError as e:
        raise Unavailable("showback answered HTTP %d" % e.code)
    except Exception as e:  # connection refused, timeout, DNS
        raise Unavailable("showback unreachable: %s" % type(e).__name__)
    try:
        items = json.loads(body)["items"]
        # The tenant filter is the server's; checked again so an ignoring server cannot inflate a balance.
        return float(sum(float(i["quantity"]) for i in items if i.get("tenant") == owner and i.get("metric") == env.get("SHOWBACK_METRIC", "llm_cost_usd")))
    except (ValueError, KeyError, TypeError):
        raise Unavailable("showback returned an unreadable answer")


# --- decision (pure given a spend function) ----------------------------------------------------

def evaluate(row, prior, now, allowance, spend):
    """The new state entry for one namespace, or None when its plan is not metered.
    `spend(owner, start, now) -> usd`; raises Unavailable."""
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
    usd = spend(row["owner"], start, now)
    suspended = usd >= amount
    state = "suspended" if suspended else "active"
    same = (prior.get("state") == state and prior.get("plan") == plan
            and prior.get("windowStart") == iso(start))
    ent = {
        "plan": plan, "planSince": plan_since, "state": state,
        "since": prior["since"] if same else iso(now),
        "windowStart": iso(start), "windowEnd": iso(end) if end else None,
        "spentUsd": round(usd, 6), "allowanceUsd": amount,
        "owner": row["owner"], "checkedAt": iso(now),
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
    spend = spend or showback_spend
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
        was = (prior or {}).get("state")
        log("ns/%s: plan %s, spend %.4f of %.2f USD, window %s..%s -> %s%s" % (
            name, ent["plan"], ent["spentUsd"], ent["allowanceUsd"], ent["windowStart"],
            ent["windowEnd"] or "lifetime", ent["state"], " (DRY_RUN)" if dry else ""))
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
                  "cannot read LLM spend from showback, state kept: " + "; ".join(unavailable), True, now)
    if not dry and new != data:
        write_state(ns, new)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "reconcile":
        reconcile(sys.argv[2])
    else:
        sys.exit("usage: llm-credit.py reconcile TMPDIR")
