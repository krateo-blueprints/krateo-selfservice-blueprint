"""A fake Zendesk for hack/test-servicedesk-authorize.sh. Local test double only.

POST /_register        {challenge, code}  what the "browser" approved (test hook)
POST /oauth/tokens     authorization_code + PKCE check; issues a numbered fake token pair
GET  /api/v2/requests.json   needs the latest access token; the requester's role comes from
                             the file named by STUB_ROLE_FILE (end-user, agent, admin) and
                             the role file containing "none" returns an empty list; every PKCE
                             verifier received is appended to STUB_VERIFIER_FILE (test hook)
"""
import base64, hashlib, http.server, json, os, sys, urllib.parse

codes = {}
issued = {"n": 0, "access": None}
port_file = sys.argv[1]


def role():
    try:
        return open(os.environ["STUB_ROLE_FILE"]).read().strip() or "end-user"
    except OSError:
        return "end-user"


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
        if u.path != "/api/v2/requests.json":
            return self.send(404, {})
        if self.headers.get("Authorization") != "Bearer " + str(issued["access"]):
            return self.send(401, {"error": "unauthorized"})
        if role() == "none":
            return self.send(200, {"requests": []})
        return self.send(200, {
            "requests": [{"id": 1, "requester_id": 42, "organization_id": 7}],
            "users": [{"id": 42, "role": role()}],
            "organizations": [{"id": 7, "name": "acme"}]})


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_port))
srv.serve_forever()
