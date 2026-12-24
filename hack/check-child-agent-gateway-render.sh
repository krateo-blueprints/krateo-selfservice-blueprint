#!/usr/bin/env bash
# LOCAL ONLY. Renders the agentgateway-policies chart with the values this chart gives a child that has agents on, at the
# version the pinned child installer pins, and checks what the child would really get. The agentgateway-policies chart lives
# in a private repository, so CI cannot fetch it anonymously and this script is not run there (no credential is added to CI).
# It needs an authenticated `git` that can read github.com/krateo-agentiko/agentgateway-policies; it reads no token itself.
# Run from the repository root: HEAVY_PRIO=cmp-impl ~/krateo/heavy.sh bash hack/check-child-agent-gateway-render.sh
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. The installer version the chart pins, its component pin for agentgateway-policies, and the chart stamped for rendering.
stamped="$tmp/selfservice"
cp -r chart "$stamped"
sed -i.bak 's/CHART_VERSION/0.0.1/' "$stamped/Chart.yaml" && rm "$stamped/Chart.yaml.bak"
# The platform-wide settings are the ChildPlatformProfile's: render with the default profile stubbed, read the pin from it.
. hack/lib-profile.sh
bash hack/profile-shim.sh "$stamped"
ver="$(profile_value childKrateo.installer.version)"
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
auth=(-H "Authorization: Bearer $tok")
digest="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$tmp/installer"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$tmp/installer.tgz"
tar -xzf "$tmp/installer.tgz" -C "$tmp/installer"
agp="$(python3 -I -c 'import sys,yaml;print(next(c["version"] for c in yaml.safe_load(open(sys.argv[1]))["components"] if c["name"]=="agentgateway-policies"))' "$tmp/installer/installer/files/component-pins.min.yaml")"
echo "child installer pin: $ver -> agentgateway-policies $agp"

# 2. The chart's own agentgateway-policies values for a child with agents and the tenant edge.
helm template ci "$stamped" -s templates/vcluster.yaml --set instanceName=ci --set childAdmin.username=ci-admin \
  --set childKrateo.ssoFederation.enabled=false \
  --set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test \
  --set childKrateo.agents.clientKey=render-only-placeholder --set childKrateo.ingress.domain=example.test \
  --set childKrateo.ingress.clusterIssuer=render-only > "$tmp/child.yaml"
python3 -I - "$tmp/child.yaml" "$tmp/values.yaml" "$tmp/values-no-guardrails.yaml" <<'PY'
import sys, copy, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "Vcluster"]
inst = yaml.safe_load(docs[0]["spec"]["experimental"]["deploy"]["vcluster"]["helm"][0]["values"])
v = inst["componentValues"]["agentgateway-policies"]
yaml.safe_dump(v, open(sys.argv[2], "w"))
c = copy.deepcopy(v)
del c["guardrails"]
yaml.safe_dump(c, open(sys.argv[3], "w"))
PY

# 3. The agentgateway-policies chart at that version.
git -c advice.detachedHead=false clone -q --depth 1 --branch "$agp" https://github.com/krateo-agentiko/agentgateway-policies "$tmp/agp"
chartdir="$tmp/agp/helm/agentgateway-policies"
sed -i.bak "s/CHART_VERSION/$agp/" "$chartdir/Chart.yaml" && rm "$chartdir/Chart.yaml.bak"

fail=0
check() { echo "$1: $2"; [ "$2" = ok ] || fail=1; }

if helm template x "$chartdir" -f "$tmp/values.yaml" > "$tmp/out.yaml" 2> "$tmp/err.txt"; then check "renders (exit 0)" ok; else check "renders (exit 0)" "FAILED: $(head -c 300 "$tmp/err.txt")"; fi
python3 -I - "$tmp/out.yaml" <<'PY' && check "one Gateway, parameters ClusterIP, no LoadBalancer Service" ok || check "one Gateway, parameters ClusterIP, no LoadBalancer Service" FAILED
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
gws = [d for d in docs if d["kind"] == "Gateway"]
assert len(gws) == 1, f"{len(gws)} Gateways"
ref = gws[0]["spec"]["infrastructure"]["parametersRef"]["name"]
params = [d for d in docs if d["kind"] == "AgentgatewayParameters" and d["metadata"]["name"] == ref]
assert len(params) == 1 and params[0]["spec"]["service"]["spec"]["type"] == "ClusterIP", "proxy Service parameters are not ClusterIP"
assert not [d for d in docs if d["kind"] == "Service" and d["spec"].get("type") == "LoadBalancer"], "a LoadBalancer Service renders"
PY

# Planted control: the same values without guardrails.enabled false must FAIL, or the check above proves nothing.
if helm template x "$chartdir" -f "$tmp/values-no-guardrails.yaml" > /dev/null 2> "$tmp/ctl.txt"; then
  check "control (guardrails left on must fail)" "FAILED: it rendered"
else
  check "control (guardrails left on must fail)" ok; echo "  control refused with: $(grep -o 'guardrails.enabled with llm.enabled=false[^.]*' "$tmp/ctl.txt" | head -1)"
fi
exit $fail
