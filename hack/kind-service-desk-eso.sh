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
# with `helm upgrade --install`); the Zendesk*Configuration kinds (their CRDs come from
# zendesk-kog and oasgen, so those objects are dropped from the render); Zendesk (the mock; the
# tokens in it are placeholders); and the mock's URL (the chart insists on https, so the rendered
# generator's URL is rewritten to the in-cluster http mock).
#
# Phases: A an existing child (the ESO children ran before the blueprint's entry matched the installer's,
# 0.19.2), B the blueprint's entry applied over it, C the installer's component upgrading the same release
# (its manifests must not differ from B's), D the blueprint's entry applied again (no change, no oscillation).
# The rotation runs after every phase.
#
# Needs kind, kubectl, helm, jq, curl, python3 with PyYAML. Env: KIND_NODE_IMAGE (optional).
set -euo pipefail
# The ESO release an existing child was created with, before the blueprint installed the installer's ESO.
legacy_ver=0.19.2; legacy_repo=https://charts.external-secrets.io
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
# The platform-wide settings are the ChildPlatformProfile's (a lookup, empty in `helm template`): stub the default profile.
bash "$here/hack/profile-shim.sh" "$work/chart" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com
# renderPreview: the platform keys os-interface and underlay-mtu (required while SSO federation is on) take the render-only stand-ins.
base=(--set instanceName=acme --set childAdmin.username=a --set renderPreview=true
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
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | jq -r .token)"
digest="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$iver" | jq -r '.layers[0].digest')"
mkdir "$work/installer"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$work/installer.tgz" && tar -xzf "$work/installer.tgz" -C "$work/installer" || { echo "could not download and unpack the installer chart" >&2; exit 1; }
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

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 120s >/dev/null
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
          image: mirror.gcr.io/library/python:3.15.3-alpine3.25@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b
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
# chart hands the installer; keep everything but the Zendesk*Configuration kinds (request, conversation, reply, history: not served here).
helm pull "oci://ghcr.io/krateo-blueprints/charts/zendesk-organisations" --version "$org_ver" -d "$work/orgchart" --untar >/dev/null
jq '.installer.values.componentValues."zendesk-organisations"' "$work/on.json" > "$work/org-values.json"
helm template zendesk-organisations "$work/orgchart/zendesk-organisations" -f "$work/org-values.json" > "$work/org.yaml"
python3 -I - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
docs = [d for d in yaml.safe_load_all(open(f"{w}/org.yaml")) if d]
out = []
for d in docs:
    if d["kind"].startswith("Zendesk") and d["kind"].endswith("Configuration"):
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

# --- 5. the release helpers ---------------------------------------------------------------------------
rel_chart() { helm -n "$eso_ns" list -o json | jq -r '[.[] | select(.name=="'"$eso_rel"'") | .chart] | join(",")'; }
manifest() { helm -n "$eso_ns" get manifest "$eso_rel" > "$1"; }
served() { echo "     served: externalsecrets $(crd_versions externalsecrets.external-secrets.io), secretstores $(crd_versions secretstores.external-secrets.io), webhooks $(crd_versions webhooks.generators.external-secrets.io), passwords $(crd_versions passwords.generators.external-secrets.io)"; }
# Every ESO apiVersion that anything a federated child installs uses, from an audit of the child installer's
# pinned charts, child-sso-federation and child-sso-identity: ExternalSecret and SecretStore at
# external-secrets.io/v1, Webhook and Password at generators.external-secrets.io/v1alpha1.
serves() { case ",$(crd_versions "$1")," in *,"$2",*) ok "$3 is served at $2";; *) fail "$3 is not served at $2 (served: $(crd_versions "$1"))";; esac; }
ready() { for d in external-secrets external-secrets-webhook external-secrets-cert-controller; do K -n "$eso_ns" rollout status "deploy/$d" --timeout=180s >/dev/null || fail "deploy/$d is not ready"; done; ok "controller, webhook and cert-controller are ready"; }
# What vcluster does with the chart's entry: helm upgrade --install, with the entry's chart, source and values.
vals=(); [ -n "$eso_vals" ] && { printf '%s' "$eso_vals" > "$work/eso-values.yaml"; vals=(-f "$work/eso-values.yaml"); }
if [[ "$eso_repo" == oci://* ]]; then bchart="${eso_repo%/}/$eso_name"; else bchart="$eso_name --repo $eso_repo"; fi
# shellcheck disable=SC2086
blueprint_entry() { helm upgrade --install "$eso_rel" $bchart --version "$eso_ver" -n "$eso_ns" --create-namespace "${vals[@]}" --wait --timeout 5m >/dev/null; }
# What the composition controller does for the installer's component: the release exists, so it upgrades it with the
# pinned chart and the composition's values (the installer sets none; the engine injects `global`).
printf 'global:\n  compositionName: external-secrets\n  compositionNamespace: %s\n  krateoNamespace: %s\n' "$eso_ns" "$eso_ns" > "$work/cdc-values.yaml"
if [[ "$ieso_repo" == oci://* ]]; then ichart="${ieso_repo%/}/$ieso_chart"; else ichart="$ieso_chart --repo $ieso_repo"; fi
# shellcheck disable=SC2086
installer_upgrade() { helm upgrade "$eso_rel" $ichart --version "$ieso_ver" -n "$eso_ns" -f "$work/cdc-values.yaml" --wait --timeout 5m >/dev/null; }

# --- 6. the blueprint's ESO is the installer's ------------------------------------------------------------
check "the chart's init-helm ESO is the installer's chart" "$eso_name" "$ieso_chart"
check "from the same source" "$eso_repo" "$ieso_repo"
check "at the same version" "$eso_ver" "$ieso_ver"
check "and passes no values, as the installer does" "$eso_vals" ""

# --- 7. phase A: a child created before this change (ESO ${legacy_ver}), with the desk's rotation -----------
echo "--- phase A: an existing child, ESO $legacy_ver from $legacy_repo"
helm upgrade --install "$eso_rel" external-secrets --repo "$legacy_repo" --version "$legacy_ver" -n "$eso_ns" --create-namespace \
  --set installCRDs=true --wait --timeout 5m >/dev/null
check "[A] one release, at the old version" "$(rel_chart)" "external-secrets-$legacy_ver"
rotation A

# --- 8. phase B: the blueprint's init-helm entry is applied (a child updated through the blueprint) ----------
echo "--- phase B: the blueprint's entry over the existing child"
blueprint_entry || fail "[B] the blueprint's entry could not upgrade the existing child's ESO"
check "[B] one release, now at the blueprint's version" "$(rel_chart)" "external-secrets-$eso_ver"
ready
served
serves externalsecrets.external-secrets.io v1 ExternalSecret
serves secretstores.external-secrets.io v1 SecretStore
serves webhooks.generators.external-secrets.io v1alpha1 Webhook
serves passwords.generators.external-secrets.io v1alpha1 Password
rotation B
manifest "$work/m-b.yaml"

# --- 9. phase C: the installer's component then upgrades the same release: nothing changes --------------------
echo "--- phase C: the installer's external-secrets ($ieso_ver) over the same release"
# What the controller would hit if it called Install: refused before anything is changed.
# shellcheck disable=SC2086
if helm install "$eso_rel" $ichart --version "$ieso_ver" -n "$eso_ns" >"$work/plain.out" 2>&1; then
  fail "a plain install under the existing release name was accepted"
fi
grep -q "cannot re-use a name that is still in use" "$work/plain.out" || fail "a plain install failed for another reason: $(tail -2 "$work/plain.out")"
ok "a plain install under the same release name is refused with 'cannot re-use a name' (so the controller's GetRelease-then-Upgrade path is the one that matters)"
rev_b="$(helm -n "$eso_ns" history "$eso_rel" -o json | jq 'length')"
installer_upgrade || fail "[C] the installer's ESO could not upgrade the release"
manifest "$work/m-c.yaml"
diff -u "$work/m-b.yaml" "$work/m-c.yaml" >"$work/m-bc.diff" || { head -40 "$work/m-bc.diff"; fail "[C] the installer's upgrade changed the release's manifests"; }
ok "[C] the installer's upgrade renders exactly the manifests the blueprint's entry did (helm revisions $rev_b to $(helm -n "$eso_ns" history "$eso_rel" -o json | jq 'length'), no content change)"
check "[C] still one release at the same version" "$(rel_chart)" "external-secrets-$eso_ver"
ready
rotation C

# --- 10. phase D: the blueprint's entry is applied again over the installer's release: no oscillation -------
echo "--- phase D: the blueprint's entry again over the installer's release"
blueprint_entry || fail "[D] the re-applied blueprint entry failed"
manifest "$work/m-d.yaml"
diff -u "$work/m-c.yaml" "$work/m-d.yaml" >"$work/m-cd.diff" || { head -40 "$work/m-cd.diff"; fail "[D] re-applying the blueprint's entry changed the release's manifests"; }
check "[D] the release stays at the installer's version" "$(rel_chart)" "external-secrets-$ieso_ver"
ok "[D] a re-apply is a no-op in content"
ready
rotation D
echo "all checks passed"
