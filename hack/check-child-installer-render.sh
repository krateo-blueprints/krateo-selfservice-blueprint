#!/usr/bin/env bash
# Renders the INSTALLER chart (public, pulled anonymously from ghcr.io, no login) at the version this chart pins for the child
# (childKrateo.installer.version), with the exact installer values this chart renders for a child, in the four shapes
# agents on/off x tenant edge on/off. For each shape it checks two renders and what the Installer CR carries:
#   - the child's own helm install (bootstrap.coreProvider.enabled true): exit 0, which includes the installer's values.schema.json;
#   - the installer's composition render (bootstrap.coreProvider.enabled false, the render the cdc runs), whose guards run before
#     any cluster lookup: exit 0. This is where inst.mcpEntryOauth (installer templates/_helpers.tpl) would refuse a child.
# `helm template` has no cluster, so no component Composition is emitted; what reaches the cluster from our values is the
# Installer CR's spec, which is what is asserted.
# Planted controls that must FAIL: an invalid exposure.type (schema), and an agentiko mcpEntry with no Keycloak values (the guard).
# Run from the repository root: HEAVY_PRIO=cmp-impl ~/krateo/heavy.sh bash hack/check-child-installer-render.sh
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

stamped="$tmp/selfservice"
cp -r chart "$stamped"
sed -i.bak 's/CHART_VERSION/0.0.1/' "$stamped/Chart.yaml" && rm "$stamped/Chart.yaml.bak"
# The platform-wide settings are the ChildPlatformProfile's: render with the default profile stubbed, read the pin from it.
. hack/lib-profile.sh
bash hack/profile-shim.sh "$stamped"
ver="$(profile_value childKrateo.installer.version)"
echo "child installer pin: $ver"
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
auth=(-H "Authorization: Bearer $tok")
digest="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$tmp/inst"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$tmp/installer.tgz"
tar -xzf "$tmp/installer.tgz" -C "$tmp/inst"
installer="$tmp/inst/installer"
kv=(--kube-version 1.36.0)   # the installer requires a Kubernetes >= 1.36 (Chart.yaml kubeVersion)

fail=0
check() { echo "$1: $2"; [ "$2" = ok ] || fail=1; }

# values <name> <agents true|false> <edge true|false>: the child installer values our chart renders.
values() {
  local args=(--set instanceName=ci --set childAdmin.username=ci-admin
    --set childKrateo.ssoFederation.enabled=false)
  [ "$2" = true ] && args+=(--set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test
    --set childKrateo.agents.clientKey=render-only-placeholder)
  [ "$3" = true ] && args+=(--set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only)
  helm template ci "$stamped" -s templates/vcluster.yaml "${args[@]}" > "$tmp/$1.vcluster.yaml"
  python3 -I - "$tmp/$1.vcluster.yaml" "$tmp/$1.values.yaml" <<'PY'
import sys, yaml
d = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x.get("kind") == "Vcluster"][0]
open(sys.argv[2], "w").write(d["spec"]["experimental"]["deploy"]["vcluster"]["helm"][0]["values"])
PY
}

for agents in true false; do
  for edge in true false; do
    name="agents-$agents-edge-$edge"
    values "$name" "$agents" "$edge"
    v="$tmp/$name.values.yaml"
    if helm template ci "$installer" "${kv[@]}" -f "$v" > "$tmp/$name.boot.yaml" 2> "$tmp/$name.err"; then check "$name: child helm install renders (schema accepts the values)" ok; else check "$name: child helm install renders (schema accepts the values)" "FAILED: $(head -c 400 "$tmp/$name.err")"; continue; fi
    if helm template ci "$installer" "${kv[@]}" -f "$v" --set bootstrap.coreProvider.enabled=false > /dev/null 2> "$tmp/$name.err"; then check "$name: composition render passes the installer's guards" ok; else check "$name: composition render passes the installer's guards" "FAILED: $(head -c 400 "$tmp/$name.err")"; fi
    python3 -I - "$tmp/$name.boot.yaml" "$agents" "$edge" <<'PY' && check "$name: the Installer CR carries our values" ok || check "$name: the Installer CR carries our values" FAILED
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
agents, edge = sys.argv[2] == "true", sys.argv[3] == "true"
# The bootstrap renders the Installer CR as text inside a ConfigMap (data key installer.yaml).
inst = [yaml.safe_load(d["data"]["installer.yaml"]) for d in docs if d.get("kind") == "ConfigMap" and "installer.yaml" in (d.get("data") or {})]
assert len(inst) == 1 and inst[0]["kind"] == "Installer", "no Installer CR in the bootstrap render"
spec = inst[0]["spec"]
# With the tenant edge the child's components stay ClusterIP (exposure.type Gateway); without it a public Service.
want = "Gateway" if sys.argv[3] == "true" else "LoadBalancer"
assert spec["exposure"]["type"] == want, f"exposure.type is {spec['exposure']['type']}, want {want}"
cv = spec["componentValues"]
ap = cv.get("agentgateway-policies", {})
assert spec["features"]["agentGateway"] is agents, f"features.agentGateway is {spec['features']['agentGateway']}"
if agents:
    assert ap["llm"]["enabled"] is False and ap["guardrails"]["enabled"] is False, "llm/guardrails not off"
    assert ap["gateway"]["parameters"]["service"]["type"] == "ClusterIP", "proxy Service not ClusterIP"
    mr = cv["model-configs"]["agentgateway"]["modelRoute"]
    assert mr["enabled"] is True and mr["url"] == "https://gateway.example.test", "modelRoute lost"
    if edge:
        assert ap["cors"]["allowOrigins"] == ["https://ci.example.test"], ap.get("cors")
        assert cv["frontend"]["config"]["AUTOPILOT_API_BASE_URL"] == "https://agent.ci.example.test", "rail URL"
    else:
        assert "cors" not in ap and "AUTOPILOT_API_BASE_URL" not in cv.get("frontend", {}).get("config", {})
else:
    for k in ("llm", "guardrails", "gateway", "cors"):
        assert k not in ap, f"agents off carries agentgateway-policies.{k}"
    assert "AUTOPILOT_API_BASE_URL" not in cv.get("frontend", {}).get("config", {}), "rail URL with agents off"
PY
  done
done

# Planted controls.
base="$tmp/agents-true-edge-true.values.yaml"
if helm template ci "$installer" "${kv[@]}" -f "$base" --set exposure.type=Nonsense > /dev/null 2> "$tmp/ctl1.txt"; then
  check "control 1 (invalid exposure.type must fail)" "FAILED: it rendered"
else check "control 1 (invalid exposure.type must fail)" ok; echo "  refused with: $(grep -m1 -o 'exposure.type[^|]*' "$tmp/ctl1.txt" | head -c 160)"; fi
cat > "$tmp/mcp.yaml" <<'Y'
componentValues:
  agentgateway-policies:
    mcpEntry:
      enabled: true
      backend: agentiko-mcp-server
Y
if helm template ci "$installer" "${kv[@]}" -f "$base" -f "$tmp/mcp.yaml" --set bootstrap.coreProvider.enabled=false > /dev/null 2> "$tmp/ctl2.txt"; then
  check "control 2 (agentiko mcpEntry without Keycloak values must fail the guard)" "FAILED: it rendered"
else check "control 2 (agentiko mcpEntry without Keycloak values must fail the guard)" ok; echo "  refused with: $(grep -m1 -o 'installer: agentgateway-policies runs mcpEntry.enabled[^.]*' "$tmp/ctl2.txt" | head -c 200)"; fi
exit $fail
