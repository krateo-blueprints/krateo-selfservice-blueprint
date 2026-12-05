#!/usr/bin/env python3
"""A fake ClickHouse HTTP endpoint for the trial-reaper credit tests.

Usage: clickhouse.py PORT CONFIG.json LOG. CONFIG (re-read per request):
  {"spend": {"<tenant>": [{"at": "<ISO>", "usd": 1.5, "priced": true}, ...]}, "down": false}
Answers the credit query's single aggregate row (JSONEachRow) from the rows whose time lies in
[param_since, param_until] for the tenants in param_tenants, and logs one line per request:
  readonly=<n> since=<..> until=<..> tenants=<..>
so a test can assert the query was read only and bounded.
"""
import datetime as dt, json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

port, cfg_path, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        q = {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).items()}
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        cfg = json.load(open(cfg_path))
        open(log_path, "a").write("readonly=%s since=%s until=%s tenants=%s\n" % (
            q.get("readonly"), q.get("param_since"), q.get("param_until"), q.get("param_tenants")))
        if cfg.get("down"):
            self.send_response(503); self.end_headers(); self.wfile.write(b"down"); return
        parse = lambda s: dt.datetime.strptime(s, "%Y-%m-%d %H:%M:%S")
        since, until = parse(q["param_since"]), parse(q["param_until"])
        tenants = [t.strip("'") for t in q["param_tenants"].strip("[]").split(",") if t]
        n = priced = 0; usd = 0.0
        for t in tenants:
            for r in cfg.get("spend", {}).get(t, []):
                at = dt.datetime.strptime(r["at"], "%Y-%m-%dT%H:%M:%SZ")
                if since <= at <= until:
                    n += 1; priced += 1 if r.get("priced", True) else 0; usd += r["usd"] if r.get("priced", True) else 0
        body = json.dumps({"requests": str(n), "priced": str(priced), "usd": usd}).encode()
        self.send_response(200); self.end_headers(); self.wfile.write(body + b"\n")


HTTPServer(("127.0.0.1", port), H).serve_forever()
