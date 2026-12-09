#!/usr/bin/env bash
# The selfservice-status RESTAction reads the Vcluster composition at a static version
# (selfservice-status/values.yaml: vclusterCompositionVersion), and chart/templates/vcluster.yaml emits the Vcluster
# at a literal apiVersion. They must be the same, or the readiness stage reads a version nothing serves.
# Usage: hack/check-vcluster-version.sh [repo-root]   (default: the current directory)
set -euo pipefail
root="${1:-.}"
status_file="${root}/selfservice-status/values.yaml"
chart_file="${root}/chart/templates/vcluster.yaml"

want="$(sed -n 's/^vclusterCompositionVersion: *\(v[0-9]*-[0-9]*-[0-9]*\) *\(#.*\)\{0,1\}$/\1/p' "${status_file}")"
[ "$(wc -l <<<"${want}")" -eq 1 ] && [ -n "${want}" ] || { echo "::error file=${status_file}::cannot read exactly one vclusterCompositionVersion"; exit 1; }

# The apiVersion line that is immediately followed by kind: Vcluster (comments and other mentions are ignored).
got="$(awk '/^apiVersion: composition\.krateo\.io\//{v=$2; next} /^kind: Vcluster$/{ if (v!="") {sub(".*/","",v); print v}; v=""; next} {v=""}' "${chart_file}")"
[ "$(wc -l <<<"${got}")" -eq 1 ] && [ -n "${got}" ] || { echo "::error file=${chart_file}::cannot find exactly one 'kind: Vcluster' with a composition.krateo.io apiVersion"; exit 1; }

# The template must take the version from the value, never carry its own literal.
if grep -nE 'composition\.krateo\.io/v[0-9]' "${root}/selfservice-status/templates/restaction.yaml"; then
  echo "::error file=${root}/selfservice-status/templates/restaction.yaml::hardcoded composition version; use .Values.vclusterCompositionVersion"
  exit 1
fi

if [ "${want}" != "${got}" ]; then
  echo "::error::Vcluster composition version differs: ${status_file} says ${want}, ${chart_file} emits ${got}. Change both together."
  exit 1
fi
echo "ok: selfservice-status and chart/templates/vcluster.yaml both use ${want}"
