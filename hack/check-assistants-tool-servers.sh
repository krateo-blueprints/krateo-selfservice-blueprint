#!/usr/bin/env bash
# Every tool server and database that the assistants' components bring is covered by a network rule (docs/child-assistants-network.md),
# and the inventory of them is the one of the child installer's pins. CI, no credential: the installer chart is public; the component
# charts are private, so their pod labels and ports are the inventory chart/ci/assistants-tool-servers.yaml, generated locally by
# hack/gen-assistants-tool-servers.py. Planted controls (hack/check-assistants-tool-servers.py) must fail.
# Run from the repository root with the CHART_VERSION placeholder stamped (CI does that).
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
. hack/lib-profile.sh
stamped="$tmp/selfservice"
cp -r chart "$stamped"
sed -i.bak 's/CHART_VERSION/0.0.1/' "$stamped/Chart.yaml" && rm "$stamped/Chart.yaml.bak"
bash hack/profile-shim.sh "$stamped"
ver="$(profile_value childKrateo.installer.version)"
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
auth=(-H "Authorization: Bearer $tok")
digest="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$tmp/installer"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "${auth[@]}" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$tmp/installer.tgz"
tar -xzf "$tmp/installer.tgz" -C "$tmp/installer"
pins="$tmp/installer/installer/files/component-pins.min.yaml"
echo "child installer pin: $ver"
fail=0
for mode in full legacy; do
  extra=()
  [ "$mode" = full ] && extra=(--set 'tenantIsolation.podCIDRs={10.240.0.0/13}' --set 'tenantIsolation.nodeResolverCIDRs={169.254.169.254/32}')
  for t in networkpolicy networkpolicy-assistants; do
    helm template ci "$stamped" -s "templates/$t.yaml" --set instanceName=ci --set childAdmin.username=ci-admin \
      --set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://gateway.example.test \
      --set childKrateo.agents.clientKey=render-only-placeholder "${extra[@]}" > "$tmp/$t-$mode.yaml"
  done
  cat "$tmp/networkpolicy-$mode.yaml" "$tmp/networkpolicy-assistants-$mode.yaml" > "$tmp/all-$mode.yaml"
  echo "== $mode isolation"
  python3 -I hack/check-assistants-tool-servers.py chart/ci/assistants-tool-servers.yaml "$tmp/all-$mode.yaml" "$pins" || fail=1
done
exit $fail
