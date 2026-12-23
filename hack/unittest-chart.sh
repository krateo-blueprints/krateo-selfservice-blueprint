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
# Snapshots (hack/check-snapshots.py): helm-unittest writes a missing snapshot instead of failing, so an emptied or deleted one
# would pass against itself. Before the run no snapshot may be empty or `{}` and each matchSnapshot must have its stored entry; after
# it, the run must not have changed a file in chart/tests/__snapshot__. To change a snapshot on purpose pass -u: the updated files are
# copied back into the repository (review them with git diff) and the first check runs again on the result.
#
# Usage: hack/unittest-chart.sh [helm unittest options]      Run from the repository root. Needs helm, the unittest plugin, PyYAML.
set -euo pipefail
root="$PWD"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -R chart "$tmp/chart"; cp -R child-platform-profile "$tmp/profile"
find "$tmp" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$tmp" -name '*.bak' -delete
helm template child-platform-profile "$tmp/profile" -s templates/profile.yaml > "$tmp/profile-cr.yaml"
cp "$tmp"/chart/tests/fixtures/*.yaml "$tmp/chart/templates/"   # test-only templates (chart/tests is not part of the package)
python3 -I "$root/hack/unittest-chart-profile.py" "$tmp/profile-cr.yaml" "$tmp/chart/tests"
python3 -I "$root/hack/check-snapshots.py" pre "$root/chart/tests"
python3 -I "$root/hack/check-managed-by-selectors.py" --self-test && python3 -I "$root/hack/check-managed-by-selectors.py" "$root/chart/templates"
update=false; for a in "$@"; do case "$a" in -u|--update-snapshot) update=true;; esac; done
rc=0; helm unittest "$@" "$tmp/chart" || rc=$?
if $update; then
  # a deliberate update: bring the run's snapshots back, except the run-time ones the determinism check owns
  for f in "$tmp"/chart/tests/__snapshot__/*.snap; do
    case "$(basename "$f")" in vcluster_config_determinism_*) ;; *) cp "$f" "$root/chart/tests/__snapshot__/";; esac
  done
  python3 -I "$root/hack/check-snapshots.py" pre "$root/chart/tests" || rc=1
else
  python3 -I "$root/hack/check-snapshots.py" post "$tmp/chart/tests" "$root/chart/tests" || rc=1
fi
exit "$rc"
