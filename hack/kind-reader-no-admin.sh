#!/usr/bin/env bash
# Live proof that a reader of a tenant's own portal cannot become an administrator of the child. Run by .github/workflows/reader-no-admin-kind.yaml on a
# throw-away kind cluster; it also runs on a disposable machine.
#
# The escalation this guards against: a person who is in the parent Keycloak's platform group `admins` AND in the tenant's reader group signs in to the
# tenant's portal. The child's authn used to put EVERY group of the parent token in the person's client certificate (O=), the child's own `admins`
# group is bound to cluster-admin, so the reader became cluster-admin of the child. The fix is the OIDCConfig's spec.onlyAllowedGroups (authn 0.83.0 and
# later), which child-parent-sso now sets by default: only the groups the OIDCConfig admits are issued.
#
# What it does (real components, made-up people; no real identity provider and no real credential):
#   1. kind, authn-crds and authn at the version under test (AUTHN_VERSION, default 0.83.0), a stand-in identity provider (a Deployment that answers
#      discovery and the code exchange for three made-up people) and the child's `admins` -> cluster-admin binding the child portal installs;
#   2. THIS checkout's child-parent-sso chart rendered and applied: the OIDCConfig, the admin binding, the reader role and binding (only the OIDCConfig's
#      discoveryURL is pointed at the stand-in; every other line is the chart's);
#   3. real sign-ins through authn's /oidc/login for: a reader who is also in `admins`, a member who is also in `admins`, and a person who is only in
#      `admins`. The certificate authn issues is used against the apiserver: its groups (kubectl auth whoami), what it may do (SelfSubjectAccessReview);
#   4. PLANTED CONTROL, the red run: the same reader with the chart rendered with onlyAllowedGroups=false (the OIDCConfig as it was before the fix) IS
#      cluster-admin. The checks of step 3 are run against that and must FAIL there: a control that cannot fail proves nothing.
# Needs kind, kubectl, helm, jq, curl, openssl, python3 with PyYAML. Run from the repository root (CHART_VERSION is stamped in a copy).
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; cd "$root"
cluster="rdr-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; chmod 700 "$work"
AUTHN_VERSION="${AUTHN_VERSION:-0.83.0}"
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
FAILS=0; N=0; PF=""
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
step() { printf '\n== %s ==\n' "$*"; }
cleanup() { rc=$?
  [ -z "$PF" ] || kill "$PF" 2>/dev/null
  [ "$rc" -eq 0 ] && [ "$FAILS" -eq 0 ] || { echo "######## diagnostics"; K get pods -A 2>&1 | tail -20; K -n krateo-system logs deploy/authn --tail=40 2>&1 | tail -40; K -n krateo-system logs deploy/mockidp --tail=20 2>&1 | tail -20; }
  kind delete cluster --name "$cluster" >/dev/null 2>&1; rm -rf "$work"; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" -eq 0 ] && [ "$rc" -eq 0 ]; exit $?; }
trap cleanup EXIT

CLIENT=child-acme.dev
MEMBER="child:acme.dev:member"; READER="child:acme.dev:reader"
ISS="https://idp.invalid/realms/krateo"            # never contacted: only the name the stand-in answers for
IDP="http://mockidp.krateo-system.svc:8080"

step "1. kind, authn $AUTHN_VERSION, a stand-in identity provider"
kind create cluster --name "$cluster" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --kubeconfig "$kc" --wait 180s >/dev/null 2>&1 || { echo "kind create failed"; exit 1; }
K create namespace krateo-system >/dev/null
openssl genrsa -out "$work/private.pem" 2048 2>/dev/null
K -n krateo-system create secret generic authn-jwt-signing-key --from-file=private.pem="$work/private.pem" >/dev/null
for c in authn-crds authn; do
  H install "$c" "oci://ghcr.io/krateo-platformops/charts/$c" --version "$AUTHN_VERSION" -n krateo-system >"$work/$c.log" 2>&1 && pass "$c $AUTHN_VERSION installed" || { fail "$c $AUTHN_VERSION: $(tail -5 "$work/$c.log")"; exit 1; }
done
K -n krateo-system rollout status deploy/authn --timeout=240s >/dev/null 2>&1 && pass "authn is running" || { fail "authn did not start"; exit 1; }
# The CRD must declare the field: an older CRD drops it silently, which is the whole point of the version floor.
[ "$(K get crd oidcconfigs.oidc.authn.krateo.io -o json | jq '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties | has("onlyAllowedGroups")')" = true ] \
  && pass "the OIDCConfig CRD declares spec.onlyAllowedGroups (read back from the cluster)" || fail "the OIDCConfig CRD of authn-crds $AUTHN_VERSION does not declare spec.onlyAllowedGroups"

K -n krateo-system apply -f - >/dev/null <<Y
apiVersion: v1
kind: ConfigMap
metadata: {name: mockidp, namespace: krateo-system}
data:
  idp.py: |
    import base64, json, time
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from urllib.parse import parse_qs
    ISS, BASE, CLIENT = "$ISS", "$IDP", "$CLIENT"
    PEOPLE = {
      "reader-code": ("reader-test", ["$READER", "admins"]),
      "member-code": ("member-test", ["$MEMBER", "admins"]),
      "admin-only-code": ("platform-admin-test", ["admins"]),
    }
    def claims(code):
        u, g = PEOPLE[code]
        return {"iss": ISS, "aud": CLIENT, "sub": "id-" + u, "exp": int(time.time()) + 3600, "preferred_username": u, "name": u,
                "email": u + "@example.invalid", "groups": g}
    class H(BaseHTTPRequestHandler):
        def _send(self, obj, code=200):
            b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
        def do_GET(self):
            if self.path.startswith("/.well-known/openid-configuration"):
                self._send({"issuer": ISS, "authorization_endpoint": BASE + "/auth", "token_endpoint": BASE + "/token", "userinfo_endpoint": BASE + "/userinfo", "jwks_uri": BASE + "/jwks", "end_session_endpoint": BASE + "/logout"})
            elif self.path.startswith("/userinfo"):
                tok = (self.headers.get("Authorization") or "").replace("Bearer ", "")
                self._send(claims(tok[3:]) if tok[3:] in PEOPLE else {}, 200 if tok[3:] in PEOPLE else 401)
            else:
                self._send({"keys": []})
        def do_POST(self):
            n = int(self.headers.get("Content-Length") or 0); form = parse_qs(self.rfile.read(n).decode())
            code = (form.get("code") or [""])[0]
            if code not in PEOPLE:
                return self._send({"error": "invalid_grant"}, 400)
            pl = base64.urlsafe_b64encode(json.dumps(claims(code)).encode()).rstrip(b"=").decode()
            self._send({"access_token": "at-" + code, "token_type": "Bearer", "id_token": "e30." + pl + ".sig"})
        def log_message(self, *a): pass
    HTTPServer(("0.0.0.0", 8080), H).serve_forever()
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: mockidp, namespace: krateo-system}
spec:
  replicas: 1
  selector: {matchLabels: {app: mockidp}}
  template:
    metadata: {labels: {app: mockidp}}
    spec:
      containers:
        - name: idp
          image: mirror.gcr.io/library/python:3.12-alpine@sha256:3ed2b2d6f92e4b4fce1ae0ea0e6759f05799626387ec288962e947565ab7d3dc
          command: ["python3", "/idp/idp.py"]
          ports: [{containerPort: 8080}]
          volumeMounts: [{name: idp, mountPath: /idp}]
      volumes: [{name: idp, configMap: {name: mockidp}}]
---
apiVersion: v1
kind: Service
metadata: {name: mockidp, namespace: krateo-system}
spec:
  selector: {app: mockidp}
  ports: [{port: 8080}]
Y
K -n krateo-system rollout status deploy/mockidp --timeout=240s >/dev/null 2>&1 && pass "the stand-in identity provider is running" || { fail "mockidp did not start"; exit 1; }
# The child portal installs a ClusterRoleBinding of its own `admins` group to cluster-admin (portal chart, rbac.admin-rbac.yaml): a fixture here.
K apply -f - >/dev/null <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: child-portal-admins-fixture}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: admins}]
Y

step "2. this checkout's child-parent-sso chart"
rm -rf "$work/cps"; cp -R child-parent-sso "$work/cps"; find "$work/cps" -name Chart.yaml -exec sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" {} +; find "$work/cps" -name '*.bak' -delete
render() { # render <outfile> [extra helm args]: the chart's output with ONLY the discovery URL pointed at the stand-in
  local out="$1"; shift
  helm template parent-sso "$work/cps" -n krateo-system --set issuer="$ISS" --set clientID="$CLIENT" --set redirectURI="https://dev.cmp.example.test/auth?kind=oidc" \
    --set "allowedGroups={$MEMBER,$READER}" --set "adminGroups={$MEMBER}" --set "readerGroups={$READER}" "$@" > "$work/r.yaml" || return 1
  python3 -I - "$work/r.yaml" "$out" "$IDP/.well-known/openid-configuration" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
for d in docs:
    if d["kind"] == "OIDCConfig":
        d["spec"]["discoveryURL"] = sys.argv[3]
yaml.safe_dump_all(docs, open(sys.argv[2], "w"))
PY
}
render "$work/fixed.yaml" && render "$work/unfixed.yaml" --set onlyAllowedGroups=false || { fail "child-parent-sso did not render"; exit 1; }
[ "$(python3 -I -c 'import sys,yaml;[print(d["spec"].get("onlyAllowedGroups")) for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"]=="OIDCConfig"]' "$work/fixed.yaml")" = True ] && pass "the chart's OIDCConfig sets onlyAllowedGroups true by default" || fail "the chart's OIDCConfig does not set onlyAllowedGroups true"
K apply -f "$work/fixed.yaml" >/dev/null && pass "the chart's objects are applied (OIDCConfig, admin binding, reader role and binding, access groups)" || { fail "apply of the chart's objects"; exit 1; }
[ "$(K -n krateo-system get oidcconfig parent-sso -o jsonpath='{.spec.onlyAllowedGroups}')" = true ] && pass "read back from the cluster: spec.onlyAllowedGroups is true (not pruned)" || fail "spec.onlyAllowedGroups was pruned or not set on the cluster"

step "3. sign-ins through authn"
K -n krateo-system port-forward svc/authn 18082:8082 >/dev/null 2>&1 & PF=$!
for i in $(seq 1 30); do curl -fs "http://127.0.0.1:18082/strategies" >/dev/null 2>&1 && break; sleep 1; done
server="$(K config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
cadata="$(K config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
verifier="$(openssl rand -hex 32)"
# signin <code> <file>: the login response into <file>; prints the HTTP status. The response carries a private key: never printed.
# fresh <user>: authn keeps a person's credential in <user>-clientconfig; drop it so a sign-in under another OIDCConfig issues a new certificate and cannot reuse an old one
fresh() { K -n krateo-system delete secret "$1-clientconfig" --ignore-not-found >/dev/null 2>&1; }
signin() { curl -s -o "$2" -w '%{http_code}' -H "X-Auth-Code: $1" -H "X-Code-Verifier: $verifier" "http://127.0.0.1:18082/oidc/login?name=parent-sso"; }
# as_person <login file> <kubeconfig out>: the kubeconfig authn issued, pointed at this cluster's apiserver (the issued one names the in-cluster address)
as_person() { jq --arg s "$server" --arg ca "$cadata" '.data | .clusters[0].cluster.server = $s | .clusters[0].cluster["certificate-authority-data"] = $ca' "$1" > "$2"; chmod 600 "$2"; }
P() { local f="$1"; shift; kubectl --kubeconfig "$f" "$@"; }
groups_of() { P "$1" auth whoami -o json 2>/dev/null | jq -c '.status.userInfo.groups // []'; }
can() { P "$1" auth can-i "${@:2}" 2>/dev/null | head -1; }

# check_reader <label> <login-file> <kubeconfig> <safe|escalated>: the same checks for the fixed and the unfixed OIDCConfig; "safe" is what must hold after the fix
check_reader() {
  local lab="$1" kcp="$3" want="$4" g adm any sec
  g="$(groups_of "$kcp")"; echo "  [$lab] the certificate's groups: $g"
  adm=$(jq 'index("admins") != null' <<<"$g"); any="$(can "$kcp" '*' '*' -A)"; sec="$(can "$kcp" get secrets -A)"
  if [ "$want" = safe ]; then
    [ "$adm" = false ] && pass "[$lab] the reader's certificate does not carry the platform group admins" || fail "[$lab] the reader's certificate carries admins"
    [ "$any" = no ] && pass "[$lab] the reader is not cluster-admin (can-i * * -A: $any)" || fail "[$lab] the reader is cluster-admin (can-i * * -A: $any)"
    [ "$sec" = no ] && pass "[$lab] the reader cannot read Secrets (can-i get secrets -A: $sec)" || fail "[$lab] the reader can read Secrets"
    [ "$(can "$kcp" get configmaps/krateo-access-groups -n krateo-system)" = yes ] && pass "[$lab] the reader still reads what the reader role grants (krateo-access-groups)" || fail "[$lab] the reader lost the reader role's read"
    P "$kcp" create clusterrolebinding rdr-probe --clusterrole=cluster-admin --user=nobody --dry-run=server >/dev/null 2>&1 && fail "[$lab] the reader can create a ClusterRoleBinding" || pass "[$lab] the reader cannot create a ClusterRoleBinding"
  else
    [ "$adm" = true ] && [ "$any" = yes ] && [ "$sec" = yes ] && pass "[$lab] CONTROL: without onlyAllowedGroups the reader carries admins and IS cluster-admin (the checks above have teeth)" \
      || fail "[$lab] CONTROL did not reproduce the escalation (admins=$adm, can-i * *: $any, secrets: $sec): the checks prove nothing"
  fi
}

fresh reader-test; code="$(signin reader-code "$work/reader.json")"; [ "$code" = 200 ] && pass "reader (also in admins) signs in: HTTP 200" || { fail "reader sign-in: HTTP $code: $(jq -c '{message:.message,reason:.details.causes[0].reason}' "$work/reader.json" 2>/dev/null)"; exit 1; }
echo "  response groups: $(jq -c '.groups' "$work/reader.json")"; as_person "$work/reader.json" "$work/reader.kc"
check_reader fixed "$work/reader.json" "$work/reader.kc" safe

fresh member-test; code="$(signin member-code "$work/member.json")"; [ "$code" = 200 ] && pass "member (also in admins) signs in: HTTP 200" || fail "member sign-in: HTTP $code"
as_person "$work/member.json" "$work/member.kc"; mg="$(groups_of "$work/member.kc")"; echo "  [member] the certificate's groups: $mg"
[ "$(jq 'index("admins") != null' <<<"$mg")" = false ] && pass "the member's certificate does not carry admins either" || fail "the member's certificate carries admins"
[ "$(can "$work/member.kc" '*' '*' -A)" = yes ] && pass "the member is still the tenant's administrator through the member group (admin binding)" || fail "the member lost the tenant admin right (adminGroups must be admitted)"

fresh platform-admin-test; code="$(signin admin-only-code "$work/adm.json")"; [ "$code" = 403 ] && pass "a person who is only in admins is refused (HTTP 403): the platform group opens no child" || fail "admin-only sign-in: HTTP $code"

step "4. planted control: the OIDCConfig as it was before the fix"
K apply -f "$work/unfixed.yaml" >/dev/null && [ "$(K -n krateo-system get oidcconfig parent-sso -o jsonpath='{.spec.onlyAllowedGroups}')" = false ] && pass "onlyAllowedGroups is false on the cluster" || fail "could not set onlyAllowedGroups false"
fresh reader-test; code="$(signin reader-code "$work/reader2.json")"; [ "$code" = 200 ] && pass "the same reader signs in: HTTP 200" || { fail "reader sign-in (control): HTTP $code"; exit 1; }
as_person "$work/reader2.json" "$work/reader2.kc"
check_reader unfixed "$work/reader2.json" "$work/reader2.kc" escalated

step "5. back to the fixed OIDCConfig: the reader is safe again"
K apply -f "$work/fixed.yaml" >/dev/null
fresh reader-test; code="$(signin reader-code "$work/reader3.json")"; [ "$code" = 200 ] || fail "reader sign-in again: HTTP $code"
as_person "$work/reader3.json" "$work/reader3.kc"; check_reader refixed "$work/reader3.json" "$work/reader3.kc" safe
