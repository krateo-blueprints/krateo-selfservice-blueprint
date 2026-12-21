#!/usr/bin/env bash
# The constant $minInstallerTagProps (chart/templates/vcluster.yaml), and the installer the profile pins, must both pin github-provider-kog-config
# >= 0.26.0 and a github-provider-kog that serves RepoCustomPropertyValue on a valid oasgen pair (hack/check-child-tag-properties-pin.py).
# An empty constant is closed: nothing to prove.
# Pulls the installer chart anonymously from ghcr.io. Run from the repository root.
#   --self-test  runs the pair rule on planted pins: the valid pairs pass, the three refused ones fail.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--self-test" ]; then
  t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT; mkdir "$t/files"
  try() { printf 'components:\n- {name: github-provider-kog, version: %s}\n- {name: oasgen-provider, version: %s}\n- {name: github-provider-kog-config, version: %s}\n' "$1" "$2" "${3:-0.26.0}" > "$t/files/component-pins.min.yaml"; python3 -I "$here/hack/check-child-tag-properties-pin.py" "$t" planted >/dev/null 2>&1; }
  for ok in "0.23.0 1.11.0" "0.23.0 1.8.6" "0.24.0 1.14.0" "0.24.1 1.17.0"; do try $ok || { echo "::error::self-test: valid pair $ok refused"; exit 1; }; done
  for bad in "0.22.1 1.11.0" "0.23.0 1.14.0" "0.22.1 1.17.0" "0.23.0 1.8.5" "0.24.0 1.13.0"; do try $bad && { echo "::error::self-test: invalid pair $bad accepted"; exit 1; }; done
  try 0.24.0 1.14.0 0.25.0 && { echo "::error::self-test: config 0.25.0 accepted"; exit 1; }
  echo "self-test ok: valid pairs pass, invalid pairs refused"; exit 0
fi
. "$here/hack/lib-profile.sh"
floor="$(sed -n 's/^{{- \$minInstallerTagProps := "\(.*\)" -}}$/\1/p' "$here/chart/templates/vcluster.yaml")"
if [ -z "${floor+x}" ] || ! grep -q 'minInstallerTagProps :=' "$here/chart/templates/vcluster.yaml"; then echo "::error::the constant \$minInstallerTagProps is gone from vcluster.yaml"; exit 1; fi
if [ -z "$floor" ]; then echo "tag properties closed (empty constant): nothing to prove"; exit 0; fi
pinned="$(profile_value childKrateo.installer.version)"
tok="$(curl -fsS "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
for ver in "$floor" "$pinned"; do
  digest="$(curl -fsS -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
  mkdir "$tmp/$ver"; curl -fsSL -H "Authorization: Bearer $tok" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$digest" -o "$tmp/$ver.tgz"; tar -xzf "$tmp/$ver.tgz" -C "$tmp/$ver"
  python3 -I "$here/hack/check-child-tag-properties-pin.py" "$tmp/$ver/installer" "$ver"
done
