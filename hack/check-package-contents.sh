#!/usr/bin/env bash
# Packages every first-class chart (a Chart.yaml one level below the repository root) the way the release does,
# and refuses a chart whose package would carry CI-only files or an unstamped placeholder. Runs on pull requests,
# so the refusal lands on the change that caused it rather than on the release.
#
# The release stamps CHART_VERSION in Chart.yaml, values.yaml and the CompositionDefinition and nothing else, then refuses to publish if
# CHART_VERSION or SOURCE_REF survives in any other member outside templates/. This repeats both halves on a
# copy of each chart: stamp those files, `helm package`, then read the archive back. It also refuses tests/
# and hack/ inside the archive, because they ship by omission (a missing .helmignore) before they ever carry a
# placeholder. Every package must also carry the STANDARD FURNITURE SET (REQUIRED below): Chart.yaml, values.yaml (the
# installer's gate fails closed without one) and values.schema.json (core-provider's crdgen builds the composition CRD
# from the chart's root schema, so a chart without one cannot register as a CompositionDefinition). Every file missing
# from a chart is listed at once. The root-schema rules (closed root declares `global`, every root `required` key is
# declared) live in hack/schema-global-check.sh.
#
# Usage: hack/check-package-contents.sh [--self-test]   (run from the repository root; needs helm)
#   --self-test  plants a chart copy without values.schema.json and requires this check to refuse it, and a copy that
#                carries the whole set to pass. Writes only under a temporary directory.
set -euo pipefail

# The standard furniture set every published chart's package carries (names relative to the chart root).
REQUIRED=(Chart.yaml values.yaml values.schema.json)

if [ "${1:-}" = "--self-test" ]; then
  here="$(cd "$(dirname "$0")/.." && pwd)"
  plant="$(mktemp -d)"
  trap 'rm -rf "${plant}"' EXIT
  cp -R "${here}/child-platform-profile-crd" "${plant}/planted"
  [ -f "${plant}/planted/values.schema.json" ] || { echo "::error::self-test: the donor chart has no values.schema.json"; exit 1; }
  # Control: the complete copy passes (an always-failing check would "catch" the plant by failing to look).
  (cd "${plant}" && bash "${here}/hack/check-package-contents.sh" >/dev/null 2>&1) || { echo "::error::self-test: a complete chart was refused"; exit 1; }
  rm "${plant}/planted/values.schema.json"
  if out="$(cd "${plant}" && bash "${here}/hack/check-package-contents.sh" 2>&1)"; then
    echo "::error::self-test: a chart without values.schema.json was accepted"; exit 1
  fi
  grep -q 'values.schema.json(missing)' <<< "${out}" || { echo "::error::self-test: refused, but not for the missing values.schema.json"; echo "${out}"; exit 1; }
  echo "self-test ok: a chart without values.schema.json is refused, a complete one passes"
  exit 0
fi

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
  # The standard furniture set: every file present in the package, every miss listed (a .helmignore must not drop one).
  # values.yaml may be empty or comment-only; values.schema.json may be the closed no-values shape.
  for req in "${REQUIRED[@]}"; do
    grep -qx "${name}/${req}" <<< "${members}" || bad="${bad} ${req}(missing)"
  done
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
    echo "::error::${dir}: the package would ship:${bad}. Add tests/ and hack/ to ${dir}/.helmignore, stamp the placeholder, or add the missing file (${REQUIRED[*]}; an empty values.yaml is fine)."
    fail=1
  else
    echo "${dir}: ok"
  fi
done

[ "${checked}" -gt 0 ] || { echo "::error::no chart was checked"; exit 1; }
echo "${checked} charts checked"
exit "${fail}"
