# In-cluster stand-in for the verdict endpoint. The run id in the query picks the behaviour:
#   r-reset*    the connection is closed without any response
#   r-500json*  HTTP 500 whose body is a valid PASS answer (is the status code visible to the policy?)
#   r-500*      HTTP 500            r-garbage*  HTTP 200 with a body that is not JSON
#   r-wrongrun* valid JSON echoing a different run id        r-slow*  answers after 60 s
#   anything else: {"verdict":"pass",...} echoing run id and blueprint
# It logs a request count, the run id and the header NAMES plus the Basic user; never the password.
import base64, json, os, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

LOCK = threading.Lock()
BY_RUN, TOTAL, AUTH_BAD = {}, [0], [0]
EXPECT = (os.environ.get("EXPECT_USER", "") + ":" + os.environ.get("EXPECT_PASS", ""))

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, body, ctype="application/json"):
        b = body.encode()
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/_stats":
            with LOCK: return self._send(200, json.dumps({"total": TOTAL[0], "by_run": BY_RUN, "auth_bad": AUTH_BAD[0]}))
        run = (q.get("param_run_id") or [""])[0]; bp = (q.get("param_blueprint") or [""])[0]
        auth = self.headers.get("Authorization", "")
        user, ok = "-", False
        if auth.startswith("Basic "):
            try:
                raw = base64.b64decode(auth[6:]).decode(); user = raw.split(":", 1)[0]; ok = (raw == EXPECT)
            except Exception: pass
        with LOCK:
            TOTAL[0] += 1; BY_RUN[run] = BY_RUN.get(run, 0) + 1; n = TOTAL[0]
            if not ok: AUTH_BAD[0] += 1
        print("REQ n=%d path=%s run_id=%s blueprint=%s scheme=%s user=%s auth_ok=%s headers=%s" % (
            n, u.path, run, bp, auth.split(" ")[0] if auth else "none", user, ok, sorted(self.headers.keys())), flush=True)
        if not ok: return self._send(403, "forbidden")
        if run.startswith("r-reset"):   # the connection dies after the request was counted: a transport error for the caller
            import socket
            try: self.request.shutdown(socket.SHUT_RDWR)
            except Exception: pass
            return
        if run.startswith("r-500json"): return self._send(500, json.dumps({"verdict": "pass", "reasons": [], "run_id": run, "blueprint": bp}))
        if run.startswith("r-500"): return self._send(500, "boom")
        if run.startswith("r-garbage"): return self._send(200, "<html>not json</html>", "text/html")
        if run.startswith("r-slow"): time.sleep(60)
        echo = "other" if run.startswith("r-wrongrun") else run
        self._send(200, json.dumps({"verdict": "pass", "reasons": [], "run_id": echo, "blueprint": bp}))

ThreadingHTTPServer(("0.0.0.0", 8123), H).serve_forever()
