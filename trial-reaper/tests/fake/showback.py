#!/usr/bin/env python3
"""A fake showback read API for the trial-reaper credit tests.

Usage: showback.py PORT CONFIG.json LOG. CONFIG (re-read per request):
  {"spend": {"<owner>": [{"day": "YYYY-MM-DD", "usd": 1.5, "metric": "llm_cost_usd"}, ...]}, "down": false}
Answers GET /v1/showback like showback 0.3.0: {"items": [...]} of daily rows (period, org, tenant, blueprint,
metric, currency, quantity, cost) for the rows with from <= day < to, tenant and metric as asked.
Logs one line per request: tenant=<> metric=<> granularity=<> from=<> to=<>
"""
import json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

port, cfg_path, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        cfg = json.load(open(cfg_path))
        open(log_path, "a").write("tenant=%s metric=%s granularity=%s from=%s to=%s\n" % (
            q.get("tenant"), q.get("metric"), q.get("granularity"), q.get("from"), q.get("to")))
        if u.path != "/v1/showback" or cfg.get("down"):
            self.send_response(503 if cfg.get("down") else 404); self.end_headers(); return
        items = []
        for r in cfg.get("spend", {}).get(q.get("tenant", ""), []):
            m = r.get("metric", "llm_cost_usd")
            if m == q.get("metric") and q["from"] <= r["day"] < q["to"]:
                items.append({"period": r["day"] + "T00:00:00Z", "org": "krateo", "tenant": q["tenant"],
                              "blueprint": "llm-gateway", "metric": m, "currency": "USD",
                              "quantity": r["usd"], "cost": r["usd"]})
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"items": items}).encode())


HTTPServer(("127.0.0.1", port), H).serve_forever()
