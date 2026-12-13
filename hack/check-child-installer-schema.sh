#!/usr/bin/env bash
# Renders the chart in several shapes and checks the child installer values of each against the values.schema.json
# of the installer chart version the chart pins (childKrateo.installer.version), pulled anonymously from ghcr.io.
# Run from the repository root with the chart's CHART_VERSION placeholder already stamped (CI does that).
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

ver="$(helm show values chart | python3 -I -c 'import sys,yaml;print(yaml.safe_load(sys.stdin)["childKrateo"]["installer"]["version"])')"
echo "child installer pin: $ver"
tok="$(curl -fsS "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
auth=(-H "Authorization: Bearer $tok")
digest="$(curl -fsS "${auth[@]}" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" \
  | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$tmp/installer"
curl -fsSL "${auth[@]}" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$tmp/installer.tgz"
tar -xzf "$tmp/installer.tgz" -C "$tmp/installer"
schema="$tmp/installer/installer/values.schema.json"

base=(--set instanceName=ci --set childAdmin.username=ci-admin --set childAdmin.password=render-only-placeholder)
render() { # name, extra helm args...
  local name="$1"; shift
  helm template ci chart "${base[@]}" "$@" > "$tmp/$name.yaml"
}
render default
render agents --set childKrateo.features.coreAgents=true --set childKrateo.features.specialistAgents=true \
  --set childKrateo.agents.enabled=true --set childKrateo.vertexAI.enabled=true \
  --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test --set childKrateo.agents.clientKey=render-only-placeholder
# Agents on with the tenant edge: adds features.agentGateway, componentValues.agentgateway-policies (llm, cors)
# and the frontend's AUTOPILOT_API_BASE_URL.
render agents-ingress --set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test \
  --set childKrateo.agents.clientKey=render-only-placeholder --set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only --set childKrateo.ssoFederation.openstackProject=render-only --set childKrateo.ssoFederation.adminGroup=render-only
render ingress --set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only --set childKrateo.ssoFederation.openstackProject=render-only --set childKrateo.ssoFederation.adminGroup=render-only
render no-sso --set childKrateo.ssoFederation.enabled=false
render rollout --set childKrateo.blueprintRollout.enabled=true
render service-desk --set childKrateo.serviceDesk.enabled=true --set childKrateo.serviceDesk.oauthClientId=render-only

python3 -I "$(dirname "$0")/check-child-installer-schema.py" "$schema" "$tmp"/*.yaml
python3 -I "$(dirname "$0")/check-child-eso-pin.py" "$tmp/installer/installer" chart/values.yaml
