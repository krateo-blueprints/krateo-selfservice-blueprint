#!/usr/bin/env python3
"""The sign-ins of hack/kind-console-sign-in.sh: two made-up people at the OpenStack console's client of a real Keycloak, over HTTP, as a browser would do it.

    console-sign-in.py state            what Keycloak holds for the console's client: its minimum level and the browser flow it is bound to
    console-sign-in.py rows off         no level: the password is enough
    console-sign-in.py rows on          a level: no authorization code without the one-time code
    console-sign-in.py rows short       the two rows of `on` that differ most from `off`

A row is one line, PASS or FAIL, with its name first. The exit status is 1 when a row is red, 2 when a sign-in could not be driven. What is printed is which questions were
asked and the level in the token; never a password, a code, a token or an admin token. They are read from the test cluster into memory only.
Environment: KUBECONFIG, NS (the people's credentials, the admin token), CONSOLE_NS and CONSOLE (the console's KeycloakClient), PORTAL, PORTAL_REDIRECT, KC_URL, REALM, WORK.
"""
import base64, hashlib, hmac, html, http.cookiejar, json, os, re, struct, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

E = os.environ
KC, REALM, NS = E["KC_URL"].rstrip("/"), E["REALM"], E["NS"]
STEP_FILE = os.path.join(E["WORK"], "last-code-step")      # a code counts once: the next one waits for the next 30 seconds, also across calls
red = 0


def kube(*a):
    r = subprocess.run(["kubectl", *a], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError("kubectl %s: exit %d" % (a[2] if len(a) > 2 else "", r.returncode))
    return r.stdout


def secret(name, key):
    return base64.b64decode(kube("-n", NS, "get", "secret", name, "-o", 'go-template={{index .data "%s"}}' % key)).decode()


def console():
    """The console's client as the chart declares it: its id and its one redirect address are not repeated here."""
    s = json.loads(kube("-n", E["CONSOLE_NS"], "get", "keycloakclients.keycloak.ogen.krateo.io", E["CONSOLE"], "-o", "json"))["spec"]
    return s["clientId"], s["redirectUris"][0]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def call(op, method, url, data=None, headers=None):
    body = None if data is None else urllib.parse.urlencode(data).encode()
    try:
        r = op.open(urllib.request.Request(url, data=body, method=method, headers=headers or {}), timeout=60)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


PLAIN = urllib.request.build_opener(NoRedirect)
OIDC = "%s/realms/%s/protocol/openid-connect" % (KC, REALM)


def admin(path):
    s, _, b = call(PLAIN, "GET", "%s/admin/realms/%s%s" % (KC, REALM, path), headers={"Authorization": "Bearer " + secret("keycloak-admin-token", "token")})
    if s != 200:
        raise RuntimeError("Keycloak's answer about %s: HTTP %d" % (path.split("?")[0], s))
    return json.loads(b)


def state():
    found = admin("/clients?clientId=" + urllib.parse.quote(console()[0]))
    if not found:
        return "no client"
    c = found[0]
    alias = {f["id"]: f["alias"] for f in admin("/authentication/flows")}
    bound = (c.get("authenticationFlowBindingOverrides") or {}).get("browser")
    return "minimum=%s flow=%s" % ((c.get("attributes") or {}).get("minimum.acr.value") or "-", alias.get(bound, "unknown") if bound else "-")


def code():
    last = int(open(STEP_FILE).read()) if os.path.exists(STEP_FILE) else 0
    while int(time.time()) // 30 <= last:
        time.sleep(1)
    now = int(time.time()) // 30
    open(STEP_FILE, "w").write(str(now))
    h = hmac.new(secret("console-people", "otp-seed").encode(), struct.pack(">Q", now), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


def question(page):
    for name, kind in (("otp", "code"), ("totp", "set-up"), ("password", "password")):
        if 'name="%s"' % name in page:
            return kind
    return None


class Browser:
    """One browser. Keycloak marks its cookies for https, its public address; here it is reached over a port-forward."""

    def __init__(self):
        jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)
        issuer = json.loads(call(PLAIN, "GET", "%s/realms/%s/.well-known/openid-configuration" % (KC, REALM))[2])["issuer"]
        self.public = issuer[:-len("/realms/" + REALM)]

    def local(self, url):
        url = html.unescape(url)
        return KC + url if url.startswith("/") else KC + url[len(self.public):] if url.startswith(self.public) else None

    def sign_in(self, client, redirect, who, answer="right", acr=None):
        """Opens the client's sign-in and answers what is asked; answer: right, wrong or none, for the one-time code. Returns (the questions, the token's claims or None)."""
        verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
        q = {"client_id": client, "response_type": "code", "scope": "openid", "redirect_uri": redirect, "state": "s", "nonce": "n", "code_challenge_method": "S256",
             "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")}
        if acr:
            q["acr_values"] = acr
        s, h, page = call(self.op, "GET", OIDC + "/auth?" + urllib.parse.urlencode(q))
        asked = []
        for _ in range(10):
            if s in (302, 303):
                to = h.get("Location", "")
                if to.startswith(redirect):
                    got = urllib.parse.parse_qs(urllib.parse.urlsplit(to).query)
                    return asked, self.token(client, redirect, got["code"][0], verifier) if "code" in got else None
                if not self.local(to):
                    raise RuntimeError("sent to an address nobody expects, after %s" % asked)
                s, h, page = call(self.op, "GET", self.local(to))
                continue
            kind = question(page)
            if s != 200 or not kind:
                title = re.search(r"<title>(.*?)</title>", page, re.S)
                raise RuntimeError("HTTP %d and no known question after %s: %s" % (s, asked, title.group(1).strip()[:80] if title else "no title"))
            asked.append(kind)
            if kind == "set-up" or (kind == "code" and answer == "none") or asked[-2:] == ["code", "code"]:
                return asked, None
            if kind == "password":
                fields = {"username": who, "password": secret("console-people", who + "-password"), "credentialId": ""}
            else:
                right = code()
                fields = {"otp": right if answer == "right" else "%06d" % ((int(right) + 1) % 1000000), "login": "Sign In"}
            form = re.search(r'<form[^>]*action="([^"]+)"', page)
            s, h, page = call(self.op, "POST", self.local(form.group(1)), fields)
        raise RuntimeError("too many questions: %s" % asked)

    def token(self, client, redirect, got, verifier):
        s, _, b = call(PLAIN, "POST", OIDC + "/token", {"grant_type": "authorization_code", "code": got, "redirect_uri": redirect, "client_id": client, "code_verifier": verifier})
        if s != 200:
            raise RuntimeError("the code was not exchanged: HTTP %d" % s)
        part = json.loads(b)["id_token"].split(".")[1]
        return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


def row(name, text, good, asked, claims):
    global red
    red |= 0 if good else 1
    print("%s %s: %s | asked %s, %s" % ("PASS" if good else "FAIL", name, text, asked or "nothing", "level %s" % claims.get("acr") if claims else "no token"), flush=True)


def rows(which):
    cid, back = console()
    portal = E["PORTAL"], E["PORTAL_REDIRECT"]
    app, bare = "with-app", "without-app"
    if which == "off":
        a, c = Browser().sign_in(cid, back, bare)
        row("person-without-app", "the password is enough", a == ["password"] and c and c["acr"] != "gold", a, c)
        b = Browser(); b.sign_in(*portal, app)
        a, c = b.sign_in(cid, back, app)
        row("portal-session", "signed in at the portal, the console asks nothing more", a == [] and c and c["acr"] != "gold", a, c)
        return
    a, c = Browser().sign_in(cid, back, bare)
    row("person-without-app", "has to set a code app up first, no token before that", a == ["password", "set-up"] and not c, a, c)
    b = Browser(); pa, pc = b.sign_in(*portal, app)
    a, c = b.sign_in(cid, back, app)
    row("portal-session", "signed in at the portal with the password, the console asks for the code alone", a == ["code"] and c and c["acr"] == "gold", a, c)
    if which == "short":
        return
    row("portal", "the portal itself asks for the password alone, as before", pa == ["password"] and pc and pc["acr"] != "gold", pa, pc)
    a, c = Browser().sign_in(cid, back, bare, acr="silver")
    row("fewer-asked", "an address that asks for a lower level gets no token either", a == ["password", "set-up"] and not c, a, c)
    a, c = Browser().sign_in(cid, back, app)
    row("person-with-app", "password and code, the token has the level", a == ["password", "code"] and c and c["acr"] == "gold", a, c)
    a, c = Browser().sign_in(cid, back, app, answer="none")
    row("code-not-given", "no token", a == ["password", "code"] and not c, a, c)
    a, c = Browser().sign_in(cid, back, app, answer="wrong")
    row("wrong-code", "asked again, no token", a == ["password", "code", "code"] and not c, a, c)
    s, _, b = call(PLAIN, "POST", OIDC + "/token", {"grant_type": "password", "client_id": cid, "username": app, "password": secret("console-people", app + "-password"), "scope": "openid"})
    why = json.loads(b).get("error") if b.startswith("{") else None
    row("password-grant", "the console's client takes no password without the sign-in page (HTTP %d, %s)" % (s, why), s in (400, 401) and why == "unauthorized_client", [], None)


if __name__ == "__main__":
    if sys.argv[1:] == ["state"]:
        print(state())
    elif len(sys.argv) == 3 and sys.argv[1] == "rows" and sys.argv[2] in ("off", "on", "short"):
        try:
            rows(sys.argv[2])
        except Exception as e:  # a sign-in that cannot be driven is no result
            print("FAIL %s: the sign-in could not be driven: %s" % (sys.argv[2], e)); sys.exit(2)
        print("== rows done"); sys.exit(red)
    else:
        sys.exit("usage: console-sign-in.py state | rows off|on|short")
