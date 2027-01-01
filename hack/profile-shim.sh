#!/usr/bin/env bash
# Lets `helm template` render the selfservice-krateo chart with no cluster, for the checks that read the rendered output.
#
# The chart reads its platform-wide settings from the ChildPlatformProfile named `default` with `lookup` and refuses to render
# without it (chart/templates/_profile.tpl). `lookup` is empty in `helm template`, so those checks would never render. This swaps
# EXACTLY ONE named template of a COPY of the chart, selfservice-krateo.profileCR (the lookup itself), for a read of
# profile-stub.json, a file this script writes into that copy. Everything after the lookup (the failure on an absent profile,
# the required-key checks, the merge into .Values) is the chart's own code, unchanged. The lookup line is covered by the
# helm-unittest suites (kubernetesProvider), which exercise it for real.
#
# The stub is the `default` ChildPlatformProfile that the child-platform-profile chart renders, so the checks see the profile a
# platform really ships. Extra arguments are passed to `helm template` of that chart: `--set childKrateo.gatedActions.enabled=true`
# renders a profile with gated actions on, validated by the profile chart's own schema.
#
# Usage: hack/profile-shim.sh <copy-of-the-chart-dir> [helm template args for child-platform-profile ...]
# Run from the repository root. The copy is modified in place; never run this on chart/ itself.
set -euo pipefail
copy="$1"; shift
root="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$copy/templates/_profile.tpl" ] || { echo "::error::$copy is not a selfservice-krateo chart copy"; exit 1; }
case "$(cd "$copy" && pwd)" in "$root/chart") echo "::error::refusing to shim the repository's own chart/"; exit 1 ;; esac

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -R "$root/child-platform-profile" "$tmp/profile"
sed -i.bak 's/CHART_VERSION/0.0.0-shim/g' "$tmp/profile/Chart.yaml"; rm -f "$tmp/profile/Chart.yaml.bak"
[ -z "${INSTALLER_VERSION:-}" ] || set -- --set "childKrateo.installer.version=$INSTALLER_VERSION" "$@"   # hack/lib-profile.sh
helm template child-platform-profile "$tmp/profile" "$@" -s templates/profile.yaml > "$tmp/cr.yaml"
python3 -I - "$tmp/cr.yaml" "$copy/profile-stub.json" <<'P'
import json, sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
assert doc["kind"] == "ChildPlatformProfile" and doc["metadata"]["name"] == "default", doc.get("kind")
json.dump(doc, open(sys.argv[2], "w"))
P
python3 -I - "$copy/templates/_profile.tpl" <<'P'
import re, sys
p = sys.argv[1]
t = open(p).read()
new = '{{- define "selfservice-krateo.profileCR" -}}{{- .Files.Get "profile-stub.json" -}}{{- end -}}'
t2, n = re.subn(r'\{\{- define "selfservice-krateo\.profileCR" -\}\}.*?\{\{- end -\}\}', new, t, count=1, flags=re.S)
assert n == 1, "profileCR define not found"
open(p, "w").write(t2)
P
