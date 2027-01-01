#!/usr/bin/env bash
# Renders the chart in several shapes and checks the child installer values of each against the values.schema.json
# of the installer chart version the chart pins (childKrateo.installer.version), pulled anonymously from ghcr.io.
# Run from the repository root with the chart's CHART_VERSION placeholder already stamped (CI does that).
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
. "$(dirname "$0")/lib-profile.sh"

# The pin lives in the ChildPlatformProfile (child-platform-profile/values.yaml), not in the blueprint's values.
ver="$(profile_value childKrateo.installer.version)"
echo "child installer pin: $ver"
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
auth=(-H "Authorization: Bearer $tok")
digest="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" \
  | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$tmp/installer"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$tmp/installer.tgz"
tar -xzf "$tmp/installer.tgz" -C "$tmp/installer"
schema="$tmp/installer/installer/values.schema.json"

# renderPreview: no cluster here, so the platform keys os-interface and underlay-mtu (required while SSO federation is on) take the render-only stand-ins.
base=(--set instanceName=ci --set childAdmin.username=ci-admin --set renderPreview=true)
# render NAME [profile args ...] [-- chart args ...]: the profile args are --set on child-platform-profile (a platform-wide
# key), the chart args --set on the blueprint (a tenant key).
render() {
  local name="$1"; shift
  local pargs=(); while [ $# -gt 0 ] && [ "$1" != -- ]; do pargs+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  profile_chart "$tmp/chart-$name" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com ${pargs[@]+"${pargs[@]}"}
  helm template ci "$tmp/chart-$name" "${base[@]}" "$@" > "$tmp/$name.yaml"
}
render default
render agents -- --set childKrateo.features.coreAgents=true --set childKrateo.features.specialistAgents=true \
  --set childKrateo.agents.enabled=true --set childKrateo.vertexAI.enabled=true \
  --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test --set childKrateo.agents.clientKey=render-only-placeholder
# Agents on with the tenant edge: adds features.agentGateway, componentValues.agentgateway-policies (llm, cors)
# and the frontend's AUTOPILOT_API_BASE_URL.
render agents-ingress -- --set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test \
  --set childKrateo.agents.clientKey=render-only-placeholder --set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only
render ingress -- --set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only
render no-sso -- --set childKrateo.ssoFederation.enabled=false
# childKrateo.keycloak.source installer (docs/child-keycloak-one-source.md): features.keycloak and componentValues.keycloak must be keys the installer declares.
render keycloak-installer --set childKrateo.keycloak.source=installer --set childKrateo.keycloak.installerSource.federationMinVersion=0.1.25 \
  -- --set childKrateo.ingress.domain=example.test --set childKrateo.ingress.clusterIssuer=render-only
render rollout --set childKrateo.blueprintRollout.enabled=true --
render service-desk -- --set childKrateo.serviceDesk.enabled=true --set childKrateo.serviceDesk.oauthClientId=render-only
# The optional conversation and reply kinds (zendesk-kog >= 0.4.0) are checked only once the pinned installer declares them: the
# installer pins zendesk-kog, and a key its schema does not declare fails the child's render (docs/service-desk.md).
if python3 -I -c 'import sys,json
z=json.load(open(sys.argv[1]))["properties"]["componentValues"]["properties"]["zendesk-kog"]["properties"]["restDefinitions"]["properties"]
sys.exit(0 if "conversation" in z and "reply" in z else 1)' "$schema"; then
  render service-desk-kinds -- --set childKrateo.serviceDesk.enabled=true --set childKrateo.serviceDesk.oauthClientId=render-only \
    --set childKrateo.serviceDesk.conversation=true --set childKrateo.serviceDesk.reply=true
else
  echo "SKIP service-desk-kinds: installer $ver does not yet declare zendesk-kog restDefinitions.conversation/reply"
fi
# The optional history kind (zendesk-kog and zendesk-organisations >= 0.5.0): same rule, both nodes must be declared.
if python3 -I -c 'import sys,json
p=json.load(open(sys.argv[1]))["properties"]["componentValues"]["properties"]
z=p["zendesk-kog"]["properties"]["restDefinitions"]["properties"]
o=p["zendesk-organisations"]["properties"]["organisations"]["items"]["properties"]
sys.exit(0 if "history" in z and "history" in o else 1)' "$schema" 2>/dev/null; then
  render service-desk-history -- --set childKrateo.serviceDesk.enabled=true --set childKrateo.serviceDesk.oauthClientId=render-only \
    --set childKrateo.serviceDesk.history=true
else
  echo "SKIP service-desk-history: installer $ver does not yet declare zendesk-kog restDefinitions.history / organisations[].history"
fi

python3 -I "$(dirname "$0")/check-child-installer-schema.py" "$schema" "$tmp"/*.yaml

# incident-provider closedReason.writers is rendered only for a child installer at or above 0.3.980, the first whose schema declares it
# (the schema refuses an undeclared key). Each of these renders is checked against the schema of ITS OWN installer version: the last one
# below the gate must carry no key and take the path out (componentValuesUnset), the first at the gate must carry the key and no such entry. Kept out of the glob above, which is the pinned version's.
schema_of() { # schema_of VERSION: prints the path of that installer chart's values.schema.json
  local v="$1" d
  d="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$v" \
    | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
  mkdir -p "$tmp/inst-$v"; curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$d" -o "$tmp/inst-$v.tgz"
  tar -xzf "$tmp/inst-$v.tgz" -C "$tmp/inst-$v"; echo "$tmp/inst-$v/installer/values.schema.json"
}
# The request list (childKrateo.serviceDesk.list): checked against the first inner installer that accepts it, the one text in
# chart/templates/_profile.tpl. While that is empty the chart refuses the switch, so there is no render to check, and this says so.
floor="$(python3 -I -c 'import re
m = re.findall(r"define \"selfservice-krateo\.deskListMinInstaller\" -\}\}\{\{- \"([^\"]*)\"", open("chart/templates/_profile.tpl").read())
assert len(m) == 1, m
print(m[0])')"
if [ -n "$floor" ]; then
  mkdir -p "$tmp/dl"
  profile_chart "$tmp/chart-dl" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com --set "childKrateo.installer.version=$floor" \
    --set 'childKrateo.serviceDesk.platform.organizations[0].namespace=default,childKrateo.serviceDesk.platform.organizations[0].name=ci' \
    --set 'childKrateo.serviceDesk.platform.organizations[0].organizationId=7001'
  helm template ci "$tmp/chart-dl" -n default "${base[@]}" --set childKrateo.serviceDesk.enabled=true --set childKrateo.serviceDesk.oauthClientId=render-only \
    --set childKrateo.serviceDesk.list=true > "$tmp/dl/$floor.yaml"
  python3 -I "$(dirname "$0")/check-child-installer-schema.py" "$(schema_of "$floor")" "$tmp/dl/$floor.yaml"
  grep -Eq '^ *organizationId: 7001$' "$tmp/dl/$floor.yaml" || { echo "::error::installer $floor: the list's settings are not in the render"; exit 1; }
else
  echo "SKIP service-desk-list: no inner installer accepts the list's settings yet, and the chart refuses the switch"
fi
mkdir -p "$tmp/cr"
for v in ${CLOSED_REASON_VERSIONS:-0.3.979 0.3.980}; do
  profile_chart "$tmp/chart-cr-$v" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com --set "childKrateo.installer.version=$v"
  helm template ci "$tmp/chart-cr-$v" "${base[@]}" > "$tmp/cr/$v.yaml"
  python3 -I "$(dirname "$0")/check-child-installer-schema.py" "$(schema_of "$v")" "$tmp/cr/$v.yaml"
  # the key itself ends in a colon; below the gate the chart names the path in componentValuesUnset instead, which has none
  if grep -q "closedReason:" "$tmp/cr/$v.yaml"; then has=yes; else has=no; fi
  if grep -q "incident-provider[.]closedReason" "$tmp/cr/$v.yaml"; then unset=yes; else unset=no; fi
  if python3 -I -c 'import sys;a=sys.argv[1].split(".");sys.exit(0 if tuple(map(int,a))>=(0,3,980) else 1)' "$v"; then want=yes; else want=no; fi
  [ "$has" = "$want" ] || { echo "::error::installer $v: closedReason rendered=$has, want $want"; exit 1; }
  [ "$unset" != "$want" ] || { echo "::error::installer $v: closedReason unset=$unset, want the opposite of rendered=$want"; exit 1; }
  echo "installer $v: closedReason rendered=$has, unset=$unset (as expected)"
done
# incident-provider's two pod-security labels, the same way: empty strings from 0.3.1087, the first whose schema declares them, taken out below.
mkdir -p "$tmp/ps"
for v in ${POD_SECURITY_VERSIONS:-0.3.1086 0.3.1087}; do
  profile_chart "$tmp/chart-ps-$v" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com --set "childKrateo.installer.version=$v"
  helm template ci "$tmp/chart-ps-$v" "${base[@]}" > "$tmp/ps/$v.yaml"
  python3 -I "$(dirname "$0")/check-child-installer-schema.py" "$(schema_of "$v")" "$tmp/ps/$v.yaml"
  if python3 -I -c 'import sys;a=sys.argv[1].split(".");sys.exit(0 if tuple(map(int,a))>=(0,3,1087) else 1)' "$v"; then want=yes; else want=no; fi
  for key in checks:namespacePodSecurity apply:recordsNamespacePodSecurity; do
    node="${key%:*}"; name="${key#*:}"
    # written means written as the empty string; a key that is there with anything else is its own error
    if grep -Eq "^ *$name: \"\" *$" "$tmp/ps/$v.yaml"; then has=yes; elif grep -Eq "^ *$name:" "$tmp/ps/$v.yaml"; then has=not-empty-string; else has=no; fi
    if grep -q "incident-provider[.]$node[.]$name\$" "$tmp/ps/$v.yaml"; then unset=yes; else unset=no; fi
    [ "$has" = "$want" ] || { echo "::error::installer $v: $node.$name rendered=$has, want $want"; exit 1; }
    [ "$unset" != "$want" ] || { echo "::error::installer $v: $node.$name unset=$unset, want the opposite of rendered=$want"; exit 1; }
    echo "installer $v: $node.$name rendered=$has, unset=$unset (as expected)"
  done
done
python3 -I "$(dirname "$0")/check-child-eso-pin.py" "$tmp/installer/installer" child-platform-profile/values.yaml
