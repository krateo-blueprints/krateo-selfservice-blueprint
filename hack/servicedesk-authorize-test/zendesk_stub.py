"""A fake Zendesk for hack/test-servicedesk-authorize.sh. Local test double only.

POST /_register        {challenge, code}  what the "browser" approved (test hook)
POST /oauth/tokens     authorization_code + PKCE check; issues a numbered fake token pair. Refuses
                       invalid_scope when cfg.allowed_scopes does not cover the requested scope.
GET  /api/v2/users/me.json     needs users:read in the token's scope (else 403); role and organization
                       from cfg; the organizations sideload when cfg.orgmode == "sideload"
GET  /api/v2/organizations/7.json   answers only when cfg.orgmode == "endpoint"
GET  /api/v2/requests.json     one request with an organizations sideload when cfg.orgmode == "requests",
                       otherwise empty
Behaviour comes from the JSON file named by STUB_CFG_FILE, re-read on every request:
{"role": "end-user", "org": "acme", "orgmode": "sideload", "allowed_scopes": "..."}.
Every PKCE verifier received is appended to STUB_VERIFIER_FILE (test hook).
"""
import base64, hashlib, http.server, json, os, sys, urllib.parse

codes = {}
issued = {"n": 0, "access": None}
port_file = sys.argv[1]


def cfg():
    c = {"role": "end-user", "org": "acme", "orgmode": "sideload", "allowed_scopes": "requests:read requests:write users:read"}
    try:
        c.update(json.load(open(os.environ["STUB_CFG_FILE"])))
    except (OSError, ValueError):
        pass
    return c


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, status, obj):
        b = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def body(self):
        return json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")

    def do_POST(self):
        b = self.body()
        if self.path == "/_register":
            codes[b["code"]] = b["challenge"]
            return self.send(200, {})
        if self.path == "/oauth/tokens":
            if b.get("grant_type") != "authorization_code" or not b.get("client_id"):
                return self.send(400, {"error": "invalid_request"})
            ch = codes.pop(b.get("code"), None)
            if ch is None:
                return self.send(400, {"error": "invalid_grant"})
            with open(os.environ["STUB_VERIFIER_FILE"], "a") as f:
                f.write(b.get("code_verifier", "") + "\n")
            v = base64.urlsafe_b64encode(hashlib.sha256(b.get("code_verifier", "").encode()).digest()).decode().rstrip("=")
            if v != ch:
                return self.send(400, {"error": "invalid_grant", "error_description": "pkce"})
            if not set((b.get("scope") or "").split()) <= set(cfg()["allowed_scopes"].split()):
                return self.send(400, {"error": "invalid_scope"})
            issued["scope"] = b.get("scope") or ""
            issued["n"] += 1
            issued["access"] = "FAKE-ACCESS-TOKEN-%d-7f3c9a1e" % issued["n"]
            return self.send(200, {
                "access_token": issued["access"],
                "refresh_token": "FAKE-REFRESH-TOKEN-%d-b81d44c2" % issued["n"],
                "token_type": "bearer", "scope": b.get("scope"),
                "expires_in": b.get("expires_in"), "refresh_token_expires_in": b.get("refresh_token_expires_in")})
        self.send(404, {})

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if self.headers.get("Authorization") != "Bearer " + str(issued["access"]):
            return self.send(401, {"error": "unauthorized"})
        c = cfg()
        org = {"id": 7, "name": c["org"]}
        if u.path == "/api/v2/users/me.json":
            if "users:read" not in issued.get("scope", "").split():
                return self.send(403, {"error": "Forbidden"})
            out = {"user": {"id": 42, "role": c["role"], "organization_id": None if c["orgmode"] == "noorg" else 7}}
            if c["orgmode"] == "sideload" and "organizations" in u.query:
                out["organizations"] = [org]
            return self.send(200, out)
        if u.path == "/api/v2/organizations/7.json":
            return self.send(200, {"organization": org}) if c["orgmode"] == "endpoint" else self.send(403, {})
        if u.path == "/api/v2/requests.json":
            if c["orgmode"] != "requests":
                return self.send(200, {"requests": []})
            return self.send(200, {"requests": [{"id": 1, "requester_id": 42, "organization_id": 7}], "organizations": [org]})
        self.send(404, {})


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_port))
srv.serve_forever()
