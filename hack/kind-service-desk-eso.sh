#!/usr/bin/env bash
# Live check, on a throw-away kind cluster this script creates and deletes (trap), that turning the
# service desk on in an SSO-federated child does not break External Secrets Operator, and that the
# token rotation the desk depends on really runs.
#
# Why it exists. A federated child already gets External Secrets Operator from this chart: an
# init-helm release `external-secrets` in krateo-system (childKrateo.operators.eso). Turning on
# childKrateo.serviceDesk adds features.serviceDesk to the child installer, whose component
# `external-secrets` (also gated on serviceDesk) is installed by the composition controller as the
# release `external-secrets` in krateo-system: the SAME release name and namespace. The controller
# upgrades a release that already exists (composition-dynamic-controller: GetRelease, then Upgrade,
# else Install). So the outcome to measure is an in-place upgrade of the chart's ESO to the
# installer's, and whether the zendesk-organisations rotation (an ESO Webhook generator plus an
# ExternalSecret) works before and after it.
#
# What is real: the chart's rendered init-helm ESO entry and desk values; the installer chart the
# chart pins (pulled anonymously, its external-secrets pin read from files/component-pins.min.yaml);
# the zendesk-organisations chart at the version that installer pins; ESO itself, its CRDs and its
# controllers; the Webhook generator and ExternalSecret reconciling against an in-cluster mock of
# POST /oauth/tokens that enforces the refresh-token chain.
# What is a stand-in, said plainly: the composition controller (the upgrade is `helm upgrade`, which
# is what the controller calls for an existing release); vcluster (the init-helm entry is installed
# with `helm upgrade --install`); the ZendeskRequestConfiguration kind (its CRD comes from
# zendesk-kog and oasgen, so that one object is dropped from the render); Zendesk (the mock; the
# tokens in it are placeholders); and the mock's URL (the chart insists on https, so the rendered
# generator's URL is rewritten to the in-cluster http mock).
#
# Needs kind, kubectl, helm, jq, curl, python3 with PyYAML. Env: KIND_NODE_IMAGE (optional).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cluster="sd-eso-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
export KUBECONFIG="$kc"
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "ok   $*"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got '$2', want '$3'"; fi; }
wait_for() { # description, tries, command...
  local d="$1" n="$2"; shift 2
  for _ in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && { ok "$d"; return 0; }; sleep 3; done
  echo "--- diagnostics"; K get externalsecrets -A -o json 2>/dev/null | jq -c '.items[] | {name: .metadata.name, status: .status}' || true
  K -n mock exec deploy/zendesk-mock -- python -c "import urllib.request;print(urllib.request.urlopen('http://localhost:8080/').read().decode())" 2>&1 || true
  K -n krateo-system logs deploy/external-secrets --tail=15 2>&1 | cut -c1-300 || true
  fail "$d (timed out)"
}

# --- 1. render the chart the way a federated child with the desk on gets it ---------------------
cp -R "$here/chart" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
base=(--set instanceName=acme --set childAdmin.username=a --set childAdmin.password=render-only
      --set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only)
helm template acme "$work/chart" "${base[@]}" > "$work/off.yaml"
helm template acme "$work/chart" "${base[@]}" --set childKrateo.serviceDesk.enabled=true \
  --set childKrateo.serviceDesk.oauthClientId=krateo-acme-public > "$work/on.yaml"
python3 -I - "$work" <<'PY'
import sys, yaml, json
w = sys.argv[1]
for n in ("off", "on"):
    v = [d for d in yaml.safe_load_all(open(f"{w}/{n}.yaml")) if d and d.get("kind") == "Vcluster"][0]
    helm = v["spec"]["experimental"]["deploy"]["vcluster"]["helm"]
    eso = [h for h in helm if h["chart"]["name"] == "external-secrets"]
    inst = [h for h in helm if h["chart"]["name"] == "installer"]
    assert len(eso) == 1 and len(inst) == 1, (n, len(eso), len(inst))
    json.dump({"eso": eso[0], "installer": {"chart": inst[0]["chart"], "values": yaml.safe_load(inst[0]["values"])}},
              open(f"{w}/{n}.json", "w"))
PY
jq -e '.installer.values.features.serviceDesk == true' "$work/on.json" >/dev/null || fail "the desk-on render has no features.serviceDesk"
jq -e '.installer.values.features | has("serviceDesk") | not' "$work/off.json" >/dev/null || fail "the desk-off render carries features.serviceDesk"
ok "desk on renders features.serviceDesk, desk off does not; both carry the init-helm ESO release"
eso_name="$(jq -r .eso.chart.name "$work/on.json")"; eso_repo="$(jq -r .eso.chart.repo "$work/on.json")"
eso_ver="$(jq -r .eso.chart.version "$work/on.json")"; eso_rel="$(jq -r .eso.release.name "$work/on.json")"
eso_ns="$(jq -r .eso.release.namespace "$work/on.json")"; eso_vals="$(jq -r '.eso.values // ""' "$work/on.json")"
echo "chart's own ESO: $eso_name $eso_ver from $eso_repo, release $eso_rel in $eso_ns"

# --- 2. the installer the chart pins, and what it installs for the desk ---------------------------
iver="$(jq -r .installer.chart.version "$work/on.json")"
tok="$(curl -fsS "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | jq -r .token)"
digest="$(curl -fsS -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$iver" | jq -r '.layers[0].digest')"
mkdir "$work/installer"
curl -fsSL -H "Authorization: Bearer $tok" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" | tar -xz -C "$work/installer"
python3 -I - "$work" <<'PY'
import sys, yaml, json
w = sys.argv[1]
pins = yaml.safe_load(open(f"{w}/installer/installer/files/component-pins.min.yaml"))["components"]
by = {c["name"]: c for c in pins}
for n in ("external-secrets", "zendesk-kog", "zendesk-organisations", "service-desk-page"):
    assert n in by, f"installer pins no {n}"
e = by["external-secrets"]
assert "serviceDesk" in (e.get("alsoFeatures") or []) or e.get("feature") == "serviceDesk", e
json.dump({k: by[k] for k in ("external-secrets", "zendesk-organisations")}, open(f"{w}/pins.json", "w"))
PY
ieso_ver="$(jq -r '."external-secrets".version' "$work/pins.json")"
ieso_repo="$(jq -r '."external-secrets".repo' "$work/pins.json")"; ieso_chart="$(jq -r '."external-secrets".chart' "$work/pins.json")"
org_ver="$(jq -r '."zendesk-organisations".version' "$work/pins.json")"
echo "installer $iver installs for serviceDesk: external-secrets $ieso_ver from $ieso_repo (release name = component name), zendesk-organisations $org_ver"
check "the installer's ESO release has the chart's ESO release name" "external-secrets" "$eso_rel"
check "and the same namespace as the child installer's krateo namespace" "krateo-system" "$eso_ns"

kind create cluster --name "$cluster" --kubeconfig "$kc" ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --wait 120s >/dev/null
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
crd_versions() { K get crd "$1" -o json | jq -r '[.spec.versions[] | select(.served) | .name] | sort | join(",")'; }

# --- 3. the mock Zendesk token endpoint ----------------------------------------------------------
K create namespace mock >/dev/null
K -n mock create configmap mock --from-file=mock.py=/dev/stdin >/dev/null <<'PY'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
state = {"n": 0, "refresh": "seed-refresh", "bad": 0}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, obj):
        b = json.dumps(obj).encode(); self.send_response(code)
        self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def do_GET(self): self._send(200, state)
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        good = (self.path == "/oauth/tokens" and body.get("grant_type") == "refresh_token"
                and body.get("client_id") == "krateo-acme-public" and body.get("refresh_token") == state["refresh"]
                and body.get("expires_in") == 172800 and body.get("refresh_token_expires_in") == 2592000)
        if not good:
            state["bad"] += 1; return self._send(400, {"error": "invalid_grant"})
        state["n"] += 1; state["refresh"] = "refresh-%d" % state["n"]
        self._send(200, {"token_type": "bearer", "access_token": "access-%d" % state["n"],
                         "refresh_token": state["refresh"], "expires_in": 172800, "refresh_token_expires_in": 2592000})
HTTPServer(("", 8080), H).serve_forever()
PY
K -n mock apply -f - >/dev/null <<'Y'
apiVersion: apps/v1
kind: Deployment
metadata: {name: zendesk-mock}
spec:
  replicas: 1
  selector: {matchLabels: {app: zendesk-mock}}
  template:
    metadata: {labels: {app: zendesk-mock}}
    spec:
      containers:
        - name: mock
          image: python:3.13-alpine
          command: [python, -u, /mock/mock.py]
          ports: [{containerPort: 8080}]
          volumeMounts: [{name: mock, mountPath: /mock}]
      volumes: [{name: mock, configMap: {name: mock}}]
---
apiVersion: v1
kind: Service
metadata: {name: zendesk-mock}
spec:
  selector: {app: zendesk-mock}
  ports: [{port: 8080}]
Y
K -n mock rollout status deploy/zendesk-mock --timeout=180s >/dev/null || fail "the mock did not start"
ok "mock token endpoint is up"

# --- 4. the rotation, as the desk renders it ------------------------------------------------------
# helm template the zendesk-organisations chart at the installer's pin with the componentValues the
# chart hands the installer; keep everything but the ZendeskRequestConfiguration (kind not served here).
helm pull "oci://ghcr.io/krateo-blueprints/charts/zendesk-organisations" --version "$org_ver" -d "$work/orgchart" --untar >/dev/null
jq '.installer.values.componentValues."zendesk-organisations"' "$work/on.json" > "$work/org-values.json"
helm template zendesk-organisations "$work/orgchart/zendesk-organisations" -f "$work/org-values.json" > "$work/org.yaml"
python3 -I - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
docs = [d for d in yaml.safe_load_all(open(f"{w}/org.yaml")) if d]
out = []
for d in docs:
    if d["kind"] == "ZendeskRequestConfiguration":
        continue
    if d["kind"] == "Webhook":
        d["spec"]["url"] = "http://zendesk-mock.mock.svc:8080/oauth/tokens"
    out.append(d)
kinds = sorted(d["kind"] for d in out)
assert "Webhook" in kinds and "ExternalSecret" in kinds, kinds
yaml.safe_dump_all(out, open(f"{w}/org-applied.yaml", "w"))
PY
org_ns="$(jq -r '.organisations[0].namespace' "$work/org-values.json")"
secret_name="$(jq -r '.organisations[0].tokenSecretRef.name' "$work/org-values.json")"
secret_key="$(jq -r '.organisations[0].tokenSecretRef.key' "$work/org-values.json")"

rotation() { # phase label
  local ph="$1"
  K apply -f - >/dev/null <<Y
apiVersion: v1
kind: Namespace
metadata: {name: $org_ns}
Y
  # placeholder tokens: the seed an authorization would write, never a real credential
  K -n "$org_ns" apply -f - >/dev/null <<Y
apiVersion: v1
kind: Secret
metadata:
  name: $secret_name
  labels: {external-secrets.io/type: webhook}
stringData: {$secret_key: seed-access, refresh_token: seed-refresh}
Y
  K apply -f "$work/org-applied.yaml" >/dev/null
  # Not count-based: ESO also reconciles when the target Secret changes, so the first rotation can be
  # followed at once by another. What must hold is the chain: every request the mock accepted carried
  # the refresh token the previous one returned (it answers 400 otherwise, and counts it).
  tok() { K -n "$org_ns" get secret "$secret_name" -o jsonpath="{.data.$secret_key}" | base64 -d; }
  seq_of() { tok | sed -n 's/^access-\([0-9][0-9]*\)$/\1/p'; }
  rotated() { [ -n "$(seq_of)" ]; }
  rotated_past() { [ "$(seq_of)" -gt "$1" ] 2>/dev/null; }
  wait_for "[$ph] the ExternalSecret rotates the seeded token" 60 rotated
  local n1; n1="$(seq_of)"
  check "[$ph] the Secret keeps its seed label and now holds the rotated refresh token" \
    "$(K -n "$org_ns" get secret "$secret_name" -o json | jq -r '(.metadata.labels["external-secrets.io/type"]) + "," + ((.data.refresh_token|@base64d) | test("^refresh-[0-9]+$") | tostring)')" "webhook,true"
  K -n "$org_ns" annotate externalsecret --all force-sync="$(date +%s)" --overwrite >/dev/null
  wait_for "[$ph] a forced second sync rotates again, from the Secret's own refresh token" 60 rotated_past "$n1"
  check "[$ph] the mock refused no request" "$(K -n mock exec deploy/zendesk-mock -- python -c "import urllib.request,json;print(json.load(urllib.request.urlopen('http://localhost:8080/'))['bad'])")" 0
  # reset for the next phase
  K delete -f "$work/org-applied.yaml" --ignore-not-found >/dev/null
  K -n "$org_ns" delete secret "$secret_name" --ignore-not-found >/dev/null
  K -n mock rollout restart deploy/zendesk-mock >/dev/null; K -n mock rollout status deploy/zendesk-mock --timeout=120s >/dev/null
}

# --- 5. phase A: what a federated child has today (the chart's own ESO) --------------------------
echo "--- phase A: the chart's init-helm ESO ($eso_ver) alone"
vals=(); [ -n "$eso_vals" ] && { printf '%s' "$eso_vals" > "$work/eso-values.yaml"; vals=(-f "$work/eso-values.yaml"); }
helm upgrade --install "$eso_rel" "$eso_name" --repo "$eso_repo" --version "$eso_ver" -n "$eso_ns" --create-namespace "${vals[@]}" --wait --timeout 5m >/dev/null
check "[A] one release, at the chart's ESO version" "$(helm -n "$eso_ns" list -o json | jq -r '[.[] | select(.name=="'"$eso_rel"'") | .chart] | join(",")')" "external-secrets-$eso_ver"
echo "     served versions: webhooks.generators $(crd_versions webhooks.generators.external-secrets.io), externalsecrets $(crd_versions externalsecrets.external-secrets.io)"
rotation A

# --- 6. phase B: the installer's component upgrades the same release -------------------------------
echo "--- phase B: the installer's external-secrets ($ieso_ver) over the same release"
# What the controller would hit if it called Install: refused before anything is changed.
if [[ "$ieso_repo" == oci://* ]]; then ichart="${ieso_repo%/}/$ieso_chart"; else ichart="$ieso_chart --repo $ieso_repo"; fi
# shellcheck disable=SC2086
if helm install "$eso_rel" $ichart --version "$ieso_ver" -n "$eso_ns" >"$work/plain.out" 2>&1; then
  fail "a plain install under the existing release name was accepted"
fi
grep -q "cannot re-use a name that is still in use" "$work/plain.out" || fail "a plain install failed for another reason: $(tail -2 "$work/plain.out")"
ok "a plain install under the same release name is refused with 'cannot re-use a name' (so the controller's GetRelease-then-Upgrade path is the one that matters)"
# shellcheck disable=SC2086
helm upgrade "$eso_rel" $ichart --version "$ieso_ver" -n "$eso_ns" --wait --timeout 5m >/dev/null || fail "the installer's ESO could not upgrade the chart's release in place"
check "[B] still one release, now at the installer's version" "$(helm -n "$eso_ns" list -o json | jq -r '[.[] | select(.name=="'"$eso_rel"'") | .chart] | join(",")')" "external-secrets-$ieso_ver"
for d in external-secrets external-secrets-webhook external-secrets-cert-controller; do
  K -n "$eso_ns" rollout status "deploy/$d" --timeout=180s >/dev/null || fail "[B] deploy/$d is not ready after the upgrade"
done
ok "[B] controller, webhook and cert-controller are ready"
echo "     served versions: webhooks.generators $(crd_versions webhooks.generators.external-secrets.io), externalsecrets $(crd_versions externalsecrets.external-secrets.io)"
[ -n "$(crd_versions webhooks.generators.external-secrets.io)" ] || fail "[B] the Webhook generator CRD is not served"
case ",$(crd_versions externalsecrets.external-secrets.io)," in *,v1,*) ok "[B] externalsecrets v1 is served";; *) fail "[B] externalsecrets v1 is not served";; esac
rotation B

# --- 7. phase C: the chart's init-helm entry applied again over the installer's release -------------
# vcluster re-runs its init-helm entries; this records what that does to a release the installer took over.
echo "--- phase C: the chart's init-helm entry applied again over the installer's release"
if helm upgrade --install "$eso_rel" "$eso_name" --repo "$eso_repo" --version "$eso_ver" -n "$eso_ns" "${vals[@]}" --wait --timeout 5m >/dev/null 2>"$work/c.err"; then
  echo "MEASURED [C] the re-applied init-helm entry now leaves the release at: $(helm -n "$eso_ns" list -o json | jq -r '[.[] | select(.name=="'"$eso_rel"'") | .chart] | join(",")')"
else
  echo "MEASURED [C] the re-applied init-helm entry FAILED: $(tail -2 "$work/c.err" | tr '\n' ' ')"
fi
echo "all checks passed"
