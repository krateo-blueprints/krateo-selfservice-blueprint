#!/usr/bin/env python3
"""USD LLM credit state, computed by trial-reaper.sh on every pass.

  llm-credit.py reconcile TMPDIR   one pass: read spend, decide, write krateo-system/llm-credit-state
  llm-credit.py metrics            serve /metrics (reaper_spend_read_errors_total{code}) on METRICS_PORT

The reaper's own loop decides WHO is a tenant, WHICH plan it is on and WHEN it signed up (the
plan chain llm.krateo.io/plan > tenant-plans > tenant-onboarding default-llm-plan > trial, the
namespace creationTimestamp): it writes one row per qualifying namespace to TMPDIR/credit-in.json.
Nothing here re-derives them.

This script never touches a key Secret. The state ConfigMap is the single source of truth: the
selfservice chart reads it (lookup) and adds suspended / suspended_until to the gateway key's
metadata, and the gateway refuses a key that carries `suspended`. Restoring access is writing
state `active`; the composition re-renders the key without the field.

  trial     credits.trialUsd, LIFETIME: spend since the signup instant.
  standard  credits.standardMonthlyUsd per ANNIVERSARY window: boundaries are the signup instant's
            day of month and time of day (day clamped to the month's last day, always computed from
            the original day: Jan 31 -> Feb 28/29 -> Mar 31). An upgrade starts a fresh window at the
            upgrade instant, and the window still ends at the next signup anniversary.
  other     not metered: no entry (a tenant that was suspended and moved to such a plan is active).

The ledger stores 5-minute windows and `/v1/usage/sum` counts a window when its START lies in
[from, to). So every boundary is aligned to a 5-minute ledger boundary, whole windows only:
  * a window START (signup, an anniversary) is FLOORED: the partial window that contains the instant
    is counted. That cannot overcount, the tenant's key does not exist before signup, so nothing was
    spent in that window before the instant. Adjacent windows share the same computed boundary
    (the end of one is the start of the next), so no ledger window falls between or into both.
  * an upgrade instant is CEILED: the partial window around it is counted toward NEITHER plan (at
    most 5 minutes of spend, in the customer's favour), so no ledger window counts toward both.
  * `to` is `now` FLOORED: the 5-minute window still filling is not read yet.

Spend = the USAGE LEDGER (showback >= 0.4.0), never the gateway log (otel_logs keeps 7 days). One call per
tenant per pass: GET /v1/usage/sum?tenant=<owner>&metric=llm_cost_usd&source=gateway&from=&to= (RFC 3339),
FINAL-deduplicated, unpriced rows counted, window at most 400 days, USD. The owner is the namespace label
krateo.io/tenant-user, the one the selfservice chart renders as `owner` on the gateway key. Spend is per
OWNER: a user with several namespaces has one balance per namespace entry, all from the same owner total.
Auth: a projected ServiceAccount token (audience `showback`, file SHOWBACK_TOKEN_FILE) as Bearer; showback
lists this ServiceAccount under auth.readers with the metric (see docs/llm-credits.md).

FAIL CLOSED ON UNKNOWN. On any non-200, an unreadable body, a unit other than USD, an unreachable showback or
a missing token, nobody is suspended and nobody is restored: the entry stays as it is, the failure is logged,
counted in reaper_spend_read_errors_total{code} and a Kubernetes Event is written. An error is never zero spend.

Per-tenant allowance OVERRIDE (admin only): ConfigMap CREDIT_NS/tenant-credit-allowances, data
<owner>: "<usd>", keyed by the OWNER (the namespace label krateo.io/tenant-user, the identity the spend
is read under). The value replaces the plan's allowance for that owner's namespaces; the window stays the
plan's. Only an admin can write krateo-system, so nothing a tenant can edit (CR values) is ever read. A missing
ConfigMap is no overrides. An entry that is not a non-negative decimal (garbage, negative, empty, nan, inf,
exponent) is IGNORED with a warning naming the tenant and the plan allowance applies: never 0 (that would
suspend), never unlimited. 0 is a valid override and suspends at any spend. The state entry records the
allowance used (allowanceUsd) and where it came from (allowanceSource: plan|override). An override does not
make an unmetered plan metered.

State: ConfigMap CREDIT_NS/llm-credit-state, one key per tenant NAMESPACE (the tenant) holding JSON:
  plan, planSince, owner, state (active|suspended), reason (trial_exhausted|monthly_limit, only when
  suspended), since, windowStart, windowEnd (null for trial), suspendedUntil (RFC 3339, only for
  monthly_limit: the window end), spentUsd, allowanceUsd (the one used), allowanceSource (plan|override), checkedAt.

Notices. At 80 % and at 100 % of the allowance the pass writes ONE Event per mark and window (reason LLMCreditNotice80 / LLMCreditNotice100,
message starting "ns/<namespace> "), and records the instant in the entry (notice80At, notice100At). The record is what keeps a second
notice away after a restart: a window that has the field never sends that mark again, and the Event has a fixed name per window, so even a
pass that crashed between the Event and the state write only updates the same Event. A new window (the plan changed, or the next
anniversary) starts without the fields. A pass that finds the spend already past 100 % sends the 100 % notice only (the 80 % mark is
recorded as passed, no Event: one customer, one message). Notices go out when blockOverLimit is set explicitly (true or false) or dryRun is
false (the chart passes DRY_NOTICES, "false" in those cases); with blocking off the 100 % text says that access continues. While the whole
reaper is in practice mode with blockOverLimit left out (DRY_NOTICES true) nothing is written and no notice is sent. An entry that is
suspended for a reason this pass did not write is left as it is, and gets no notice. A hand run (ONESHOT=1 with DRY_RUN on) changes nothing.

Env: CREDIT_NS, DRY_CREDITS (1 = blocking off: nobody is blocked, earlier suspensions are released; falls back to DRY, the older name), DRY_NOTICES, MASTER_DRY, KUBECONFIG, CREDIT_NOW (ISO UTC, test clock),
CREDIT_TRIAL_USD, CREDIT_STANDARD_MONTHLY_USD, SHOWBACK_URL, SHOWBACK_METRIC (default llm_cost_usd),
SHOWBACK_SOURCE (default gateway), SHOWBACK_TOKEN_FILE, SHOWBACK_TIMEOUT (seconds), METRICS_PORT,
METRICS_FILE.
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


class Unavailable(Exception):
    """Spend could not be read: the caller must change nothing. `code` labels the error counter."""
    def __init__(self, msg, code="error"):
        super().__init__(msg)
        self.code = str(code)


LEDGER_STEP = 300  # seconds: the ledger's window size


# --- window math (pure) ------------------------------------------------------------------------

def parse_ts(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(UTC)


def iso(t):
    return t.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def floor5(t):
    """t floored to the 5-minute ledger boundary (seconds and microseconds dropped)."""
    t = t.astimezone(UTC)
    return t.replace(minute=t.minute - t.minute % 5, second=0, microsecond=0)


def ceil5(t):
    """t ceiled to the next 5-minute ledger boundary (t itself when it is on one)."""
    f = floor5(t)
    return f if f == t.astimezone(UTC) else f + dt.timedelta(seconds=LEDGER_STEP)


def add_months(start, n):
    """start + n calendar months, the day clamped to the target month's last day. Always
    computed from the ORIGINAL day, so Jan 31 -> Feb 28/29 -> Mar 31 (never drifts to the 28th)."""
    y, m = divmod(start.year * 12 + (start.month - 1) + n, 12)
    day = min(start.day, calendar.monthrange(y, m + 1)[1])
    return start.replace(year=y, month=m + 1, day=day)


def boundary(signup, n):
    """The n-th anniversary of the signup instant, floored to the ledger boundary. The end of window n-1
    and the start of window n are this same value."""
    return floor5(add_months(signup, n))


def anniversary_window(signup, now):
    """The [start, end) window between two signup anniversaries that contains `now`."""
    if now < boundary(signup, 0):
        return boundary(signup, 0), boundary(signup, 1)
    n = (now.year - signup.year) * 12 + (now.month - signup.month)
    while n > 0 and boundary(signup, n) > now:
        n -= 1
    while boundary(signup, n + 1) <= now:
        n += 1
    return boundary(signup, n), boundary(signup, n + 1)


def window_for(plan, signup, now, plan_since):
    """(start, end or None) of the window the allowance of `plan` is counted over."""
    if plan == "trial":
        return floor5(signup), None
    start, end = anniversary_window(signup, now)
    if plan_since:
        # An upgrade starts a fresh window: spend before it is not carried. CEIL, so the 5-minute window
        # that straddles the upgrade counts toward neither plan.
        first = ceil5(plan_since)
        if first > start:
            start = first
    return start, end


# --- spend (showback, read only) --------------------------------------------------------------

def rfc3339(t):
    return t.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def showback_spend(owner, start, now, env=os.environ):
    """USD of `owner` in the ledger over the whole 5-minute windows whose start is in [start, floor5(now)).
    One call to GET /v1/usage/sum. Raises Unavailable, with a code for reaper_spend_read_errors_total."""
    first, last = start, floor5(now)
    if first >= last:
        return 0.0  # nothing can have been recorded yet; no read is made
    url = env.get("SHOWBACK_URL", "")
    if not url:
        raise Unavailable("SHOWBACK_URL is not set", "config")
    try:
        with open(env.get("SHOWBACK_TOKEN_FILE", "/var/run/secrets/showback/token")) as f:
            token = f.read().strip()
    except OSError:
        raise Unavailable("the showback token cannot be read", "token")
    if not token:
        raise Unavailable("the showback token is empty", "token")
    metric = env.get("SHOWBACK_METRIC", "llm_cost_usd")
    q = urllib.parse.urlencode({
        "tenant": owner, "metric": metric, "source": env.get("SHOWBACK_SOURCE", "gateway"),
        "from": rfc3339(first), "to": rfc3339(last),
    })
    req = urllib.request.Request(url.rstrip("/") + "/v1/usage/sum?" + q, method="GET",
                                 headers={"Authorization": "Bearer " + token})
    try:
        with urllib.request.urlopen(req, timeout=float(env.get("SHOWBACK_TIMEOUT", "20"))) as r:
            status, body = r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        raise Unavailable("showback answered HTTP %d" % e.code, e.code)
    except Exception as e:  # connection refused, timeout, DNS
        raise Unavailable("showback unreachable: %s" % type(e).__name__, "network")
    if status != 200:
        raise Unavailable("showback answered HTTP %d" % status, status)
    try:
        d = json.loads(body)
        unit, qty, records = d["unit"], float(d["quantity"]), d.get("records")
    except (ValueError, KeyError, TypeError):
        raise Unavailable("showback returned an unreadable answer", "body")
    if records == 0 and qty == 0:
        return 0.0  # a range with no records has no unit (showback answers ""): a real, verified zero
    if not isinstance(unit, str) or unit.upper() != "USD":
        raise Unavailable("showback answered unit %r, not USD" % (unit,), "unit")
    if qty != qty or qty < 0:
        raise Unavailable("showback returned an impossible quantity", "body")
    return qty


# --- error counter -----------------------------------------------------------------------------

def counters_path(env=os.environ):
    return env.get("METRICS_FILE") or os.path.join(env.get("TMPDIR", "/tmp"), "reaper-spend-read-errors.json")


def count_error(code, env=os.environ):
    """reaper_spend_read_errors_total{code} += 1, persisted across passes in a file the `metrics` server reads."""
    p = counters_path(env)
    try:
        cur = json.load(open(p))
    except (OSError, ValueError):
        cur = {}
    cur[str(code)] = int(cur.get(str(code), 0)) + 1
    try:
        tmp = p + ".tmp"
        json.dump(cur, open(tmp, "w"))
        os.replace(tmp, p)
    except OSError as e:
        log("WARN cannot persist the error counter: %s" % e)


def gauges_path(env=os.environ):
    return counters_path(env) + ".gauges"


def write_gauges(g, env=os.environ):
    """The last pass's counts (the preview of who is over the limit), for the `metrics` server."""
    p = gauges_path(env)
    try:
        tmp = p + ".tmp"
        json.dump(g, open(tmp, "w"))
        os.replace(tmp, p)
    except OSError as e:
        log("WARN cannot persist the gauges: %s" % e)


def render_metrics(env=os.environ):
    try:
        cur = json.load(open(counters_path(env)))
    except (OSError, ValueError):
        cur = {}
    try:
        g = json.load(open(gauges_path(env)))
    except (OSError, ValueError):
        g = None
    out = ["# HELP reaper_spend_read_errors_total Failed spend reads from showback, by HTTP status or failure kind.",
           "# TYPE reaper_spend_read_errors_total counter"]
    out += ['reaper_spend_read_errors_total{code="%s"} %d' % (k, v) for k, v in sorted(cur.items())]
    if g:
        out += ["# HELP reaper_credit_metered_tenants Metered tenants whose spend was read in the last pass.",
                "# TYPE reaper_credit_metered_tenants gauge",
                "reaper_credit_metered_tenants %d" % g["metered"],
                "# HELP reaper_credit_over_allowance_tenants Tenants at or over their allowance in the last pass, by reason. They are blocked only while reaper_credit_blocking is 1.",
                "# TYPE reaper_credit_over_allowance_tenants gauge"]
        out += ['reaper_credit_over_allowance_tenants{reason="%s"} %d' % (k, v) for k, v in sorted(g["over"].items())]
        out += ["# HELP reaper_credit_at_80_percent_tenants Tenants at or over 80 % of their allowance in the last pass.",
                "# TYPE reaper_credit_at_80_percent_tenants gauge",
                "reaper_credit_at_80_percent_tenants %d" % g["at80"],
                "# HELP reaper_credit_blocking 1 when the credit pass is live (over-limit customers are blocked), 0 in the practice mode.",
                "# TYPE reaper_credit_blocking gauge",
                "reaper_credit_blocking %d" % (0 if g["dry"] else 1)]
    return "\n".join(out) + "\n"


def serve_metrics(env=os.environ):
    import http.server

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path.split("?")[0] != "/metrics":
                self.send_response(404); self.end_headers(); return
            b = render_metrics(env).encode()
            self.send_response(200); self.send_header("Content-Type", "text/plain; version=0.0.4"); self.end_headers()
            self.wfile.write(b)
    http.server.ThreadingHTTPServer(("0.0.0.0", int(env.get("METRICS_PORT", "9102"))), H).serve_forever()


# --- allowance overrides (pure) -----------------------------------------------------------------

OVERRIDE_CM = "tenant-credit-allowances"
_USD = re.compile(r"^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$")


def parse_overrides(data):
    """({owner: usd}, [warning]) from the ConfigMap's data. A value that is not a non-negative decimal
    (empty, negative, text, nan, inf, exponent, a sign) is dropped with a warning naming the tenant, never
    echoing the value: that tenant keeps its plan allowance. Garbage is neither 0 nor unlimited."""
    out, warns = {}, []
    for owner, raw in sorted((data or {}).items()):
        v = raw.strip() if isinstance(raw, str) else ""
        usd = float(v) if _USD.match(v) else None
        if usd is None or usd != usd or usd == float("inf"):  # a 400-digit string overflows float
            warns.append("tenant %s: ignoring its entry in %s (not a non-negative finite decimal USD amount); "
                         "the plan allowance applies" % (owner, OVERRIDE_CM))
            continue
        out[owner] = usd
    return out, warns


# --- decision (pure given a spend function) ----------------------------------------------------

def evaluate(row, prior, now, allowance, spend, overrides=None):
    """The new state entry for one namespace, or None when its plan is not metered.
    `overrides` maps owner -> USD and replaces the plan's allowance (the window stays the plan's).
    `spend(owner, start, now) -> usd`; raises Unavailable."""
    plan = row["plan"]
    amount = allowance.get(plan)
    if amount is None:
        return None
    source = "plan"
    if overrides and row["owner"] in overrides:
        amount, source = overrides[row["owner"]], "override"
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
    same_window = prior.get("plan") == plan and prior.get("windowStart") == iso(start)
    ent = {
        "plan": plan, "planSince": plan_since, "state": state,
        "since": prior["since"] if same else iso(now),
        "windowStart": iso(start), "windowEnd": iso(end) if end else None,
        "spentUsd": round(usd, 6), "allowanceUsd": amount, "allowanceSource": source,
        "owner": row["owner"], "checkedAt": iso(now),
    }
    if row.get("namespaceUID"):
        ent["namespaceUID"] = row["namespaceUID"]
    # What the portal shows: the amount with two decimals, and when it was last published. usedAt is NOT the time of the pass: it moves
    # when the shown amount or the state changes, or when the last value is an hour old, so the copy in the customer's namespace is not
    # rewritten on every pass just for a clock.
    ent["usedUsd"] = "%.2f" % usd
    p_at = prior.get("usedAt")
    p_at_ts = None
    if isinstance(p_at, str) and p_at:
        try:
            p_at_ts = parse_ts(p_at)
        except ValueError:
            p_at_ts = None
    fresh = (p_at_ts is not None and prior.get("usedUsd") == ent["usedUsd"] and prior.get("state") == state
             and 0 <= (now - p_at_ts).total_seconds() < USED_REFRESH_SECONDS)
    ent["usedAt"] = p_at if fresh else iso(now)
    if suspended:
        ent["reason"] = "trial_exhausted" if plan == "trial" else "monthly_limit"
        if end:
            ent["suspendedUntil"] = iso(end)
    if same_window:
        # what was already announced in THIS window stays announced; a new window starts clean
        for f in NOTICE_FIELDS.values():
            if isinstance(prior.get(f), str) and prior[f]:
                ent[f] = prior[f]
    return ent


USED_REFRESH_SECONDS = 3600   # usedAt moves with a change of the shown amount or of the state, and otherwise at most once an hour

NOTICE_FIELDS = {80: "notice80At", 100: "notice100At"}
NOTICE_REASONS = {80: "LLMCreditNotice80", 100: "LLMCreditNotice100"}


def notices_due(ent):
    """The marks of this entry that have been reached and not yet announced in its window, as a list of
    (mark, announce): the 100 % mark alone when both are due (announce False for the skipped 80 %), the 80 % mark
    alone below the limit. Nothing for an allowance of 0 (such an entry is suspended from the start)."""
    amount = ent["allowanceUsd"]
    if not amount or amount <= 0:
        return []
    due = []
    spent = ent["spentUsd"]
    if spent >= amount and not ent.get(NOTICE_FIELDS[100]):
        if not ent.get(NOTICE_FIELDS[80]):
            due.append((80, False))
        due.append((100, True))
    elif spent >= 0.8 * amount and not ent.get(NOTICE_FIELDS[80]):
        due.append((80, True))
    return due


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
        return False
    return True


# --- passes ------------------------------------------------------------------------------------

def config():
    env = os.environ
    dry_credits = (env.get("DRY_CREDITS") or env.get("DRY", "1")) == "1"
    return {
        "ns": env.get("CREDIT_NS", "krateo-system"),
        "dry": dry_credits,
        "master_dry": (env.get("MASTER_DRY") if env.get("MASTER_DRY") not in (None, "") else ("1" if dry_credits else "0")) == "1",
        "preview": env.get("MASTER_DRY") == "1" and env.get("ONESHOT") == "1",
        # DRY_NOTICES (set by the chart): "1" = the 80 / 100 % notices are not sent. It is 1 only when blockOverLimit is left out AND dryRun is
        # true; an operator who sets blockOverLimit (true or false) has opted in, so with false the notices go out and nobody is blocked.
        "notices_dry": (env.get("DRY_NOTICES") if env.get("DRY_NOTICES") not in (None, "") else (env.get("MASTER_DRY") or ("1" if dry_credits else "0"))) in ("1", "true"),
        "now": parse_ts(env["CREDIT_NOW"]) if env.get("CREDIT_NOW") else dt.datetime.now(UTC),
        "allowance": {"trial": float(env.get("CREDIT_TRIAL_USD", "7.5")),
                      "standard": float(env.get("CREDIT_STANDARD_MONTHLY_USD", "40"))},
    }


def strip(entry):
    return {k: v for k, v in entry.items() if not k.startswith("_")}


def send_notices(ns, name, ent, now, blocking=True):
    """One Event per mark and window, then the instant in the entry. The entry is written after this by the
    caller: an Event that could not be written leaves no record, so the next pass tries again (the Event has a
    fixed name per window, so a repeat updates the same object)."""
    key = re.sub(r"[^0-9A-Za-z]", "", ent["windowStart"])
    for mark, announce in notices_due(ent):
        if announce:
            if mark == 100:
                msg = ("ns/%s spent %.4f of %.2f USD (%s plan): the allowance is used up, LLM access is suspended (%s)" % (
                    name, ent["spentUsd"], ent["allowanceUsd"], ent["plan"], ent.get("reason", "limit"))) if blocking else (
                    "ns/%s spent %.4f of %.2f USD (%s plan): the allowance is used up (blocking is off, access continues)" % (
                    name, ent["spentUsd"], ent["allowanceUsd"], ent["plan"]))
            else:
                msg = "ns/%s spent %.4f of %.2f USD (%s plan): 80 %% of the allowance is used" % (
                    name, ent["spentUsd"], ent["allowanceUsd"], ent["plan"])
            if not event(ns, "llm-credit-%s-notice%d-%s" % (name, mark, key), NOTICE_REASONS[mark], msg, False, now):
                return
            log("ns/%s: NOTICE %d %% sent" % (name, mark))
        ent[NOTICE_FIELDS[mark]] = iso(now)


BLOCK_REASONS = ("trial_exhausted", "monthly_limit")   # the only reasons this pass ever writes on a suspended entry


def unblocked(ent, prior, now):
    """The entry as written while blocking is OFF: the figures and the notice marks stay, nobody is suspended. `since` moves only
    when the state really changed (a suspended prior)."""
    e = dict(ent)
    e["state"] = "active"
    e.pop("reason", None)
    e.pop("suspendedUntil", None)
    e["since"] = (prior or {}).get("since") if (prior or {}).get("state") == "active" and (prior or {}).get("since") else iso(now)
    return e


def releasable(prior):
    """A suspension this pass itself set: state suspended with one of the reasons it writes. Anything else stays."""
    return isinstance(prior, dict) and prior.get("state") == "suspended" and prior.get("reason") in BLOCK_REASONS


def reconcile(tmp, cfg=None, spend=None):
    cfg = cfg or config()
    spend = spend or showback_spend
    ns, now, dry = cfg["ns"], cfg["now"], cfg["dry"]
    # dry = blocking OFF. master_dry = the whole reaper is in practice mode (DRY_RUN; unset follows blocking, as before the switches).
    # preview = a pass run by hand (ONESHOT=1) while the environment has DRY_RUN on (MASTER_DRY=1, which `kubectl exec ... env ONESHOT=1 DRY_RUN=1`
    # forces): it changes nothing. The code checks exactly these two; a DRY_RUN=1 without ONESHOT=1 is the running loop itself.
    # With blocking off a pass still RELEASES the suspensions it set itself, and, unless the whole reaper is in practice mode, sends
    # the notices and keeps the figures current. With blocking on it is what it always was.
    master_dry = cfg.get("master_dry", dry)
    preview = cfg.get("preview", False)
    release = dry and not preview
    notify = not preview and not cfg.get("notices_dry", master_dry)
    write_all = not preview and (not dry or notify)
    try:
        inp = json.load(open(os.path.join(tmp, "credit-in.json")))
    except (OSError, ValueError):
        log("no input from the reaper, nothing to do")
        return
    data = read_state(ns)
    if data is None:
        log("the credit state cannot be read: nothing was changed, nobody was released, blocked or notified")
        return  # cannot read the state: change nothing
    overrides, warns = parse_overrides(inp.get("allowances"))
    for w in warns:
        log("WARN " + w)
    new = dict(data)
    unavailable = []
    counts = {"metered": 0, "over": {}, "at80": 0, "dry": dry, "released": 0, "other": 0}
    for row in inp["rows"]:
        name = row["namespace"]
        try:
            prior = json.loads(data[name]) if name in data else None
        except ValueError:
            prior = None
        if isinstance(prior, dict) and row.get("namespaceUID") and prior.get("namespaceUID") not in (None, "", row["namespaceUID"]):
            log("ns/%s: the entry was written for another namespace of this name: starting a new one" % name)
            prior = None
        try:
            ent = evaluate(row, prior, now, cfg["allowance"], spend, overrides)
        except Unavailable as e:
            unavailable.append("ns/%s: %s" % (name, e))
            count_error(e.code)
            log("reaper_spend_read_errors_total{code=\"%s\"} +1" % e.code)
            log("ns/%s: spend unknown (%s) -- state kept: %s" % (name, e, (prior or {}).get("state", "none")))
            if release and releasable(prior):   # switching blocking off needs no spend figure
                new[name] = json.dumps(unblocked(prior, prior, now), sort_keys=True)
                counts["released"] += 1
                log("ns/%s: RELEASED (blocking is off)" % name)
                event(ns, "llm-credit-%s-restored-%d" % (name, now.timestamp()), "LLMCreditRestored",
                      "ns/%s: blocking is switched off, LLM access resumes" % name, False, now)
            continue
        if ent is None:
            if prior:
                log("ns/%s: plan %s is not metered; dropping its credit state" % (name, row["plan"]))
                new.pop(name, None)
                if prior.get("state") == "suspended" and not preview and (not dry or release):
                    event(ns, "llm-credit-%s-restored-%d" % (name, now.timestamp()), "LLMCreditRestored",
                          "ns/%s moved to unmetered plan %s: LLM access resumes" % (name, row["plan"]), False, now)
            continue
        was = (prior or {}).get("state")
        log("ns/%s: plan %s, spend %.4f of %.2f USD (%s), window %s..%s -> %s%s" % (
            name, ent["plan"], ent["spentUsd"], ent["allowanceUsd"], ent["allowanceSource"], ent["windowStart"],
            ent["windowEnd"] or "lifetime", ent["state"], " (DRY_RUN)" if dry else ""))
        counts["metered"] += 1
        if ent["state"] == "suspended":
            counts["over"][ent.get("reason", "unknown")] = counts["over"].get(ent.get("reason", "unknown"), 0) + 1
        if ent["allowanceUsd"] and ent["spentUsd"] >= 0.8 * ent["allowanceUsd"]:
            counts["at80"] += 1
        if not dry:
            send_notices(ns, name, ent, now)
            new[name] = json.dumps(ent, sort_keys=True)
        elif preview:
            continue
        else:
            # blocking is OFF. An entry suspended for a reason this pass did not write is left exactly as it is: no notice for it either
            # (the mark could not be stored, so the same Event would go out on every pass).
            left_alone = isinstance(prior, dict) and prior.get("state") == "suspended" and not releasable(prior)
            if notify and not left_alone:
                send_notices(ns, name, ent, now, blocking=False)
            if releasable(prior):
                counts["released"] += 1
                log("ns/%s: RELEASED (blocking is off)" % name)
                event(ns, "llm-credit-%s-restored-%d" % (name, now.timestamp()), "LLMCreditRestored",
                      "ns/%s: blocking is switched off, LLM access resumes" % name, False, now)
                new[name] = json.dumps(unblocked(ent, prior, now), sort_keys=True)
            elif left_alone:
                counts["other"] += 1   # suspended for a reason this pass did not write: left as it is
                log("ns/%s: still suspended for another reason (%s): left as it is" % (name, prior.get("reason", "none")))
            elif write_all:
                new[name] = json.dumps(unblocked(ent, prior, now), sort_keys=True)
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
    over_total = sum(counts["over"].values())
    log("SUMMARY: %d metered tenant(s) read, %d at or over their allowance (%s), %d at or over 80 %%; %s" % (
        counts["metered"], over_total,
        ", ".join("%s %d" % kv for kv in sorted(counts["over"].items())) or "none",
        counts["at80"],
        ("blocking is OFF: nobody is blocked; %d suspension(s) this pass had set were released, %d still suspended for another reason%s" % (
            counts["released"], counts["other"], "" if write_all or release else "; nothing is written (preview)")) if dry
        else "blocking is ON: those at or over the allowance are refused with 402"))
    if os.environ.get("ONESHOT") != "1":   # a pass run by hand (kubectl exec) must not overwrite the running loop's gauges
        write_gauges(counts)
    live = set(inp.get("namespaces", []))
    for gone_ns in [k for k in new if live and k not in live]:
        log("ns/%s: namespace is gone, dropping its credit state" % gone_ns)
        new.pop(gone_ns)
    if unavailable:
        log("WARNING: spend unreadable for %d namespace(s); nobody was suspended or restored for them" % len(unavailable))
        if not dry:
            event(ns, "llm-credit-spend-unavailable", "LLMCreditSpendUnavailable",
                  "cannot read LLM spend from showback, state kept: " + "; ".join(unavailable), True, now)
    if not preview and (not dry or write_all or counts["released"]) and new != data:
        write_state(ns, new)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "reconcile":
        reconcile(sys.argv[2])
    elif len(sys.argv) == 2 and sys.argv[1] == "metrics":
        serve_metrics()
    else:
        sys.exit("usage: llm-credit.py reconcile TMPDIR | metrics")
