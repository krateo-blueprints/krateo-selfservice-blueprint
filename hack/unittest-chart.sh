#!/usr/bin/env bash
# helm unittest for the selfservice-krateo chart (chart/), with the ChildPlatformProfile faked.
#
# The chart refuses to render without the profile named `default` (chart/templates/_profile.tpl) and reads it with `lookup`, which only
# a faked cluster answers (kubernetesProvider). Every suite therefore needs a profile object, and the profile is the whole of the
# platform-wide settings: hundreds of lines that would otherwise be pasted into every test file. Instead a test file says only what
# is different from the default, in a `profile:` map written like `set:` (dotted paths), at suite or test level:
#
#   profile:
#     childKrateo.gatedActions.enabled: true
#
# This script copies the chart, renders the default profile the child-platform-profile chart ships (so the tests run against
# what the platform ships, not a copy), and writes into the COPY of each test a kubernetesProvider object holding that profile with the
# overrides applied. A suite's own kubernetesProvider (ConfigMaps, Namespaces, ...) is kept. `helm unittest chart` on its own
# fails every suite, with the profile message: that is the chart refusing to render without its profile.
#
# Usage: hack/unittest-chart.sh [helm unittest options]      Run from the repository root. Needs helm, the unittest plugin, PyYAML.
set -euo pipefail
root="$PWD"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -R chart "$tmp/chart"; cp -R child-platform-profile "$tmp/profile"
find "$tmp" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$tmp" -name '*.bak' -delete
helm template child-platform-profile "$tmp/profile" -s templates/profile.yaml > "$tmp/profile-cr.yaml"
python3 -I "$root/hack/unittest-chart-profile.py" "$tmp/profile-cr.yaml" "$tmp/chart/tests"
helm unittest "$@" "$tmp/chart"
