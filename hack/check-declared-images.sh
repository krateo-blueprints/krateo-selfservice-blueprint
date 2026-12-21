#!/usr/bin/env bash
# The Chart.yaml annotation krateo.io/images of chart/ (read by the release image gate) must be exactly the images the profile makes the
# chart emit under a key the gate's `image:` scan does not read: childKrateo.ssoFederation.keystoneImage of child-platform-profile.
#   1. the declaration equals the profile's default keystoneImage (so a bump of one without the other fails);
#   2. the render emits that ref as `keystoneImage:` (the declaration is not stale), for the default profile and the one in chart/ci;
#   3. planted controls: a declaration that differs by one character must fail 1, and a profile that differs must fail 2.
# Run from the repository root. Needs helm, python3 with PyYAML. No cluster.
set -euo pipefail
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
. "$(dirname "$0")/lib-profile.sh"

declared() { python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["annotations"]["krateo.io/images"].strip())' "$1"; }
want="$(profile_value childKrateo.ssoFederation.keystoneImage)"
got="$(declared chart/Chart.yaml)"
[ "$got" = "$want" ] || { echo "::error::chart/Chart.yaml krateo.io/images is '$got', the profile's keystoneImage is '$want'"; exit 1; }
echo "declaration = profile keystoneImage: $want"

render() { # name, profile args: the keystoneImage the chart renders
  profile_chart "$tmp/$1" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com "${@:2}"
  helm template ci "$tmp/$1" -f hack/render-diff/full-child.yaml | sed -n 's/^ *keystoneImage: *//p' | sort -u
}
[ "$(render default)" = "$want" ] || { echo "::error::the render does not emit $want as keystoneImage"; exit 1; }
echo "the render emits it as keystoneImage"
# chart/ci's profile (generated from the profile chart) says the same.
ci="$(python3 -I -c 'import sys,yaml
for d in yaml.safe_load_all(open("chart/ci/profile-objects.yaml")):
    if d and d.get("kind")=="ChildPlatformProfile": print(d["spec"]["childKrateo"]["ssoFederation"]["keystoneImage"])')"
[ "$ci" = "$want" ] || { echo "::error::chart/ci/profile-objects.yaml carries $ci"; exit 1; }

# Control 1: the declaration moved by one character must fail the equality.
sed "s#keystone-oidc:2025.1-ubuntu_jammy#keystone-oidc:2025.1-ubuntu_jammx#" chart/Chart.yaml > "$tmp/Chart.drift.yaml"
[ "$(declared "$tmp/Chart.drift.yaml")" != "$want" ] || { echo "::error::planted control 1 NOT detected"; exit 1; }
echo "control 1 ok: a drifted declaration differs from the profile"
# Control 2: a profile with another keystone image renders another ref, so the declaration would be stale.
other="$(render other --set childKrateo.ssoFederation.keystoneImage=ghcr.io/krateo-blueprints/keystone-oidc:planted)"
[ "$other" != "$got" ] || { echo "::error::planted control 2 NOT detected: the render ignored the profile"; exit 1; }
echo "control 2 ok: a profile with another image renders another ref ($other)"
