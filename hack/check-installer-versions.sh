#!/usr/bin/env bash
# The checks of the inner installer for every version of chart/ci/installer-versions: the versions a platform may be given of its own
# (childKrateo.installer.platforms). The scripts are those of the default version, told the version through INSTALLER_VERSION.
# Pulls the installer chart anonymously from ghcr.io. Run from the repository root with the CHART_VERSION placeholder stamped.
#   --self-test   a version that is not published must fail, for that reason
set -euo pipefail
if [ "${1:-}" = --self-test ]; then
  out="$(mktemp)"; trap 'rm -f "$out"' EXIT
  if INSTALLER_VERSION=0.3.100000 bash hack/check-child-installer-schema.sh >"$out" 2>&1; then echo "FAIL  self-test: a version that is not published passes"; exit 1; fi
  grep -q "child installer pin: 0.3.100000" "$out" && grep -q "404" "$out" || { echo "FAIL  self-test: the unpublished version failed for another reason"; tail -5 "$out"; exit 1; }
  echo "PASS  self-test: a version that is not published is refused"; exit 0
fi
n=0
while read -r v; do
  case "$v" in ''|'#'*) continue ;; esac
  n=$((n + 1)); echo "== inner installer $v"
  INSTALLER_VERSION="$v" bash hack/check-child-installer-schema.sh
  INSTALLER_VERSION="$v" bash hack/check-child-installer-render.sh
done < chart/ci/installer-versions
[ "$n" -gt 0 ] || { echo "FAIL  chart/ci/installer-versions names no version"; exit 1; }
echo "PASS  $n version(s) besides the default"
