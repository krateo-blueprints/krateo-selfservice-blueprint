#!/usr/bin/env bash
# Packages every first-class chart (a Chart.yaml one level below the repository root) the way the release does,
# and refuses a chart whose package would carry CI-only files or an unstamped placeholder. Runs on pull requests,
# so the refusal lands on the change that caused it rather than on the release.
#
# The release stamps CHART_VERSION in Chart.yaml, values.yaml and the CompositionDefinition and nothing else, then refuses to publish if
# CHART_VERSION or SOURCE_REF survives in any other member outside templates/. This repeats both halves on a
# copy of each chart: stamp those files, `helm package`, then read the archive back. It also refuses tests/
# and hack/ inside the archive, because they ship by omission (a missing .helmignore) before they ever carry a
# placeholder. Every package must also carry a values.yaml (the installer's gate refuses a chart without one).
#
# Run from the repository root. Needs helm. Writes only under a temporary directory.
set -euo pipefail

root="$PWD"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
version="0.0.0-ci"
fail=0
checked=0

for chart_yaml in */Chart.yaml; do
  dir="${chart_yaml%/Chart.yaml}"
  name="$(sed -n 's/^name: *//p' "${chart_yaml}" | head -n1)"
  [ -n "${name}" ] || { echo "::error::${dir}: no name in Chart.yaml"; fail=1; continue; }

  stage="${work}/stage/${dir}"
  mkdir -p "${work}/stage" "${work}/out"
  cp -R "${root}/${dir}" "${stage}"
  for f in "${stage}/Chart.yaml" "${stage}/values.yaml" "${stage}"/compositiondefinition*.yaml; do
    [ -f "${f}" ] || continue
    sed -i.bak "s/CHART_VERSION/${version}/g; s/SOURCE_REF/ci/g" "${f}"
    rm -f "${f}.bak"
  done

  tgz="${work}/out/${name}-${version}.tgz"
  helm package "${stage}" --destination "${work}/out" >/dev/null
  [ -f "${tgz}" ] || { echo "::error::${dir}: helm package produced no ${name}-${version}.tgz"; fail=1; continue; }

  members="$(tar -tzf "${tgz}")"
  # The control: an unreadable archive would pass every check below by failing to look.
  grep -qx "${name}/Chart.yaml" <<< "${members}" || { echo "::error::${dir}: ${name}/Chart.yaml is not in the package"; fail=1; continue; }
  checked=$((checked + 1))

  bad=""
  # The platform installer's gate fails closed on a chart without a values.yaml, so every published chart ships one
  # (an empty or comment-only file when the chart has no values), and a .helmignore must not drop it.
  grep -qx "${name}/values.yaml" <<< "${members}" || bad="${bad} values.yaml(missing)"
  while IFS= read -r member; do
    case "${member}" in
      "${name}/tests/"*|"${name}/hack/"*) bad="${bad} ${member#"${name}/"}(CI-only)" ;;
    esac
  done <<< "${members}"
  while IFS= read -r member; do
    case "${member}" in "${name}/templates/"*|*/) continue ;; esac
    if tar -xzOf "${tgz}" "${member}" | grep -q -E 'CHART_VERSION|SOURCE_REF'; then
      bad="${bad} ${member#"${name}/"}(placeholder)"
    fi
  done <<< "${members}"

  if [ -n "${bad}" ]; then
    echo "::error::${dir}: the package would ship:${bad}. Add tests/ and hack/ to ${dir}/.helmignore, stamp the placeholder, or add the missing values.yaml (an empty one is fine)."
    fail=1
  else
    echo "${dir}: ok"
  fi
done

[ "${checked}" -gt 0 ] || { echo "::error::no chart was checked"; exit 1; }
echo "${checked} charts checked"
exit "${fail}"
