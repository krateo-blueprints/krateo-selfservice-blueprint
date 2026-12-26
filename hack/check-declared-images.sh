#!/usr/bin/env bash
# The Keystone image has ONE source: the child-sso-federation chart the profile pins, which names the image it was proven with.
# The profile's childKrateo.ssoFederation.keystoneImage is empty, and the chart then passes no `keystoneImage:` to the federation release.
#   1. the profile's default is empty, and so is the generated one in chart/ci;
#   2. the default render emits no `keystoneImage:` key (nothing overrides the federation chart), in own mode; external mode: chart/tests/openstack_sso_on_test.yaml;
#   3. a replacement carrying a digest is passed through, a different one does not pass for it, and one without a digest is refused, naming the key (planted controls).
# Chart.yaml therefore declares no image (krateo.io/images): the chart emits none of its own for this key.
# Run from the repository root. Needs helm, python3 with PyYAML. No cluster.
set -euo pipefail
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
. "$(dirname "$0")/lib-profile.sh"

want="$(profile_value childKrateo.ssoFederation.keystoneImage)"
[ -z "$want" ] || { echo "::error::the profile's childKrateo.ssoFederation.keystoneImage is '$want': it must be empty, the federation chart names the image"; exit 1; }
echo "profile keystoneImage is empty"
if grep -q 'krateo.io/images' chart/Chart.yaml; then echo "::error::chart/Chart.yaml declares krateo.io/images, but the chart emits no image of its own for keystoneImage"; exit 1; fi

ci="$(python3 -I -c 'import sys,yaml
for d in yaml.safe_load_all(open("chart/ci/profile-objects.yaml")):
    if d and d.get("kind")=="ChildPlatformProfile": print(d["spec"]["childKrateo"]["ssoFederation"].get("keystoneImage",""))')"
[ -z "$ci" ] || { echo "::error::chart/ci/profile-objects.yaml carries keystoneImage '$ci'"; exit 1; }

parsed() { # the keystoneImage lines of a render on stdin, parsed, so that quoting does not matter; an empty value is shown as its whole line
  { grep '^ *keystoneImage:' || true; } | python3 -I -c 'import sys,yaml
for line in sys.stdin:
    print(yaml.safe_load(line)["keystoneImage"] or "empty: " + line.strip())' | sort -u
}
render() { # name, values file, extra profile args: the keystoneImage lines the chart renders
  local name="$1" values="$2"; shift 2
  profile_chart "$tmp/$name" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com "$@"
  helm template ci "$tmp/$name" -f "$values" | parsed
}
own="$(render own hack/render-diff/full-child.yaml)" # an assignment, so a render that fails stops the script instead of reading as "empty"
[ -z "$own" ] || { echo "::error::the default render passes keystoneImage (own mode)"; exit 1; }
echo "own mode: the default render passes no keystoneImage"

dig="ghcr.io/krateo-blueprints/keystone-oidc:planted@sha256:$(printf '0%.0s' $(seq 64))"
[ "$(render pinned hack/render-diff/full-child.yaml --set childKrateo.ssoFederation.keystoneImage="$dig")" = "$dig" ] \
  || { echo "::error::planted control: a digest-pinned replacement was not passed through"; exit 1; }
echo "control ok: a digest-pinned replacement is passed through"
other="${dig%0}1" # deliberately different in its last character: the comparison above must refuse it, quoted and unquoted
for line in "      keystoneImage: $other" "      keystoneImage: \"$other\""; do
  got="$(parsed <<<"$line")"
  [ "$got" = "$other" ] && [ "$got" != "$dig" ] || { echo "::error::planted control: a different digest was not refused ($line)"; exit 1; }
done
echo "control ok: a different digest is refused, quoted and unquoted"
if render loose hack/render-diff/full-child.yaml --set childKrateo.ssoFederation.keystoneImage=ghcr.io/krateo-blueprints/keystone-oidc:2025.1-ubuntu_jammy >"$tmp/loose.out" 2>"$tmp/loose.err"; then
  echo "::error::planted control: a replacement without a digest was accepted"; exit 1
fi
grep -q 'childKrateo.ssoFederation.keystoneImage' "$tmp/loose.err" || { echo "::error::the refusal does not name the key"; cat "$tmp/loose.err"; exit 1; }
echo "control ok: a replacement without a digest is refused, naming the key"
