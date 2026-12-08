#!/usr/bin/env python3
"""A fake showback 0.4.0 read API for the trial-reaper credit tests (enforces auth and the exact query).

Standalone: showback.py PORT CONFIG.json LOG   (CONFIG is re-read on every request)
In-process: make_server(get_config, log_fn) -> HTTPServer (port 0), see test_credit.py.

CONFIG:
  {"tokens":  {"<bearer token>": "<TokenReview username>"},        # unknown or missing token -> 401
   "readers": {"<username>": ["llm_cost_usd"] | "*"},               # not listed / wrong metric -> 403
   "records": {"<tenant>": [{"start": "RFC3339", "usd": 1.5, "metric": "llm_cost_usd", "source": "gateway", "unit": "USD"}]},
   "status": 500,        # optional: answer every authenticated read with this status
   "unit": "EUR"}        # optional: override the unit of an answer with records (an empty range has unit "", as showback 0.4.0)

GET /v1/usage/sum takes EXACTLY tenant, metric, source, from, to (RFC 3339 UTC); anything else is 400.
It sums the records of the tenant, metric and source whose window START is in [from, to) and answers
{tenant, metric, source, from, to, quantity, unit, records}. Each request is logged as one line:
  user=<name|-> tenant=<> metric=<> source=<> from=<> to=<>
"""
import datetime as dt
import json
import re
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

RFC = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
PARAMS = {"tenant", "metric", "source", "from", "to"}


def ts(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")


def make_server(get_config, log_fn, port=0):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, code, body=None):
            self.send_response(code); self.send_header("Content-Type", "application/json"); self.end_headers()
            self.wfile.write(json.dumps(body if body is not None else {"error": code}).encode())

        def do_GET(self):
            cfg = get_config()
            u = urllib.parse.urlparse(self.path)
            raw = urllib.parse.parse_qs(u.query, keep_blank_values=True)
            q = {k: v[0] for k, v in raw.items()}
            auth = self.headers.get("Authorization", "")
            user = cfg.get("tokens", {}).get(auth[7:]) if auth.startswith("Bearer ") else None
            log_fn("user=%s tenant=%s metric=%s source=%s from=%s to=%s" % (
                user or "-", q.get("tenant"), q.get("metric"), q.get("source"), q.get("from"), q.get("to")))
            if u.path != "/v1/usage/sum":
                return self.reply(404)
            if user is None:
                return self.reply(401)
            allowed = cfg.get("readers", {}).get(user)
            if allowed is None or (allowed != "*" and q.get("metric") not in allowed):
                return self.reply(403)
            if cfg.get("status"):
                return self.reply(cfg["status"])
            if set(q) != PARAMS or any(len(v) != 1 for v in raw.values()) or not all(RFC.match(q[k]) for k in ("from", "to")) \
                    or not q["tenant"] or q["from"] >= q["to"]:
                return self.reply(400, {"error": "bad query: %s" % sorted(q)})
            lo, hi = ts(q["from"]), ts(q["to"])
            rows = [r for r in cfg.get("records", {}).get(q["tenant"], [])
                    if r.get("metric", "llm_cost_usd") == q["metric"] and r.get("source", "gateway") == q["source"]
                    and lo <= ts(r["start"]) < hi]
            self.reply(200, {"tenant": q["tenant"], "metric": q["metric"], "source": q["source"], "from": q["from"], "to": q["to"],
                             "quantity": sum(r["usd"] for r in rows), "unit": cfg.get("unit", "USD") if rows else "", "records": len(rows)})
    return HTTPServer(("127.0.0.1", port), H)


if __name__ == "__main__":
    port, cfg_path, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    make_server(lambda: json.load(open(cfg_path)), lambda line: open(log_path, "a").write(line + "\n"), port).serve_forever()
