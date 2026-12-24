#!/usr/bin/env bash
# Checks the break-glass admin page's widgets against the frontend CRDs the child runs: the version of the frontend-crds chart that the
# child installer (childKrateo.installer.version of the root chart) pins as `frontend-crd`, both pulled anonymously
# from ghcr.io. Each rendered widget's spec is validated against its kind's openAPIV3Schema, and a planted wrong type
# must fail, so a validator that checks nothing cannot pass.
# Run from the repository root with the CHART_VERSION placeholder already stamped (CI does that).
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

pull() { # repository path, tag, destination directory
  local tok digest
  tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:$1:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
  digest="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    "https://ghcr.io/v2/$1/manifests/$2" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
  mkdir -p "$3"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" "https://ghcr.io/v2/$1/blobs/$digest" -o "$3.tgz" && tar -xzf "$3.tgz" -C "$3" && rm -f "$3.tgz"
}

inst="$(helm show values child-platform-profile | python3 -I -c 'import sys,yaml;print(yaml.safe_load(sys.stdin)["childKrateo"]["installer"]["version"])')"
pull krateo-platformops/charts/installer "$inst" "$tmp/installer"
fe="$(python3 -I -c 'import sys,yaml;print(next(c["version"] for c in yaml.safe_load(open(sys.argv[1]))["components"] if c["name"]=="frontend-crd"))' \
  "$tmp/installer/installer/files/component-pins.min.yaml")"
echo "child installer $inst pins frontend-crd $fe"
pull krateo-platformops/charts/frontend-crds "$fe" "$tmp/crds"

helm template break-glass break-glass --namespace krateo-system --set pamHop.serviceAccount.name=ci-pam-hop --set portal.enabled=true > "$tmp/rendered.yaml"
python3 -I "$(dirname "$0")/check-widgets.py" "$tmp/crds/frontend-crds/templates" "$tmp/rendered.yaml"
