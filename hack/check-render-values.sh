#!/usr/bin/env bash
# The root chart's Chart.yaml annotation krateo.io/render-values names a file inside the package that core-provider renders the
# chart with, as user values, to record its images. This packages the chart as the release does and refuses when the annotation is
# missing, points outside the package or at a file the package does not carry, when the file does not render (helm validates it
# against values.schema.json), or when the chart renders without it (instanceName must stay required, with no default).
#
# Run from the repository root. Needs helm. Writes only under a temporary directory.
set -euo pipefail

root="$PWD"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
version="0.0.0-ci"

cp -R "${root}/chart" "${work}/chart"
for f in "${work}/chart/Chart.yaml" "${work}/chart/values.yaml" "${work}"/chart/compositiondefinition*.yaml; do
  [ -f "${f}" ] || continue
  sed -i.bak "s/CHART_VERSION/${version}/g; s/SOURCE_REF/ci/g" "${f}"
  rm -f "${f}.bak"
done

path="$(helm show chart "${work}/chart" | sed -n 's/^  krateo\.io\/render-values: *//p' | tr -d "\"'")"
[ -n "${path}" ] || { echo "::error::chart/Chart.yaml has no krateo.io/render-values annotation"; exit 1; }
case "${path}" in /*|..|../*|*/../*|*/..) echo "::error::krateo.io/render-values '${path}' must be a relative path inside the package"; exit 1 ;; esac

helm package "${work}/chart" --destination "${work}/out" >/dev/null
name="$(sed -n 's/^name: *//p' "${work}/chart/Chart.yaml" | head -n1)"
tgz="${work}/out/${name}-${version}.tgz"
tar -tzf "${tgz}" | grep -qx "${name}/${path}" || { echo "::error::krateo.io/render-values '${path}' is not in the package"; exit 1; }

mkdir "${work}/unpacked"
tar -xzf "${tgz}" -C "${work}/unpacked"
# core-provider's render, as it is: the packaged chart, render-values.yaml, no cluster (`lookup` empty), no shim. renderPreview in the file
# makes the chart use its stand-in profile, so this must render, and the images it emits must be every image the chart can emit
# (hack/image-refs.py possible: the profile's image keys and the registry literals in the templates). Without the flag, the same values
# must fail with the profile message.
cp -R "${work}/unpacked/${name}" "${work}/asis"
helm template check "${work}/asis" -f "${work}/asis/${path}" > "${work}/asis.yaml" \
  || { echo "::error::the packaged chart does not render with ${path} and no cluster: core-provider could not record its images"; exit 1; }
python3 -I "${root}/hack/image-refs.py" rendered "${work}/asis.yaml" > "${work}/rendered-refs"
python3 -I "${root}/hack/image-refs.py" possible > "${work}/possible-refs"
if ! diff "${work}/rendered-refs" "${work}/possible-refs"; then
  echo "::error::the render with ${path} does not emit exactly the images the chart can emit (< rendered, > possible): switch on what is missing in ${path}"; exit 1
fi
sed '/^renderPreview:/d' "${work}/asis/${path}" > "${work}/asis/no-preview.yaml"
if helm template check "${work}/asis" -f "${work}/asis/no-preview.yaml" > "${work}/asis-no.yaml" 2> "${work}/asis-no.err"; then
  echo "::error::the chart renders with no cluster without renderPreview: the profile requirement is gone"; exit 1
fi
grep -q 'ChildPlatformProfile named "default"' "${work}/asis-no.err" \
  || { echo "::error::without renderPreview the render failed for another reason than the absent profile"; cat "${work}/asis-no.err"; exit 1; }
echo "render-values: renders with no cluster and emits every possible image ($(tr '\n' ' ' < "${work}/rendered-refs")); without renderPreview it fails on the profile"
# The chart reads the ChildPlatformProfile with `lookup` and refuses to render without it, and `helm template` has no cluster: the
# unpacked copy gets the default profile stubbed (hack/profile-shim.sh swaps only the lookup), so what is proven here is what it
# was before: the preview file is packaged, schema-valid, and instanceName stays required.
bash "${root}/hack/profile-shim.sh" "${work}/unpacked/${name}"
# Rendered from the package, as core-provider sees it.
helm template check "${work}/unpacked/${name}" -f "${work}/unpacked/${name}/${path}" >/dev/null \
  || { echo "::error::the packaged chart does not render with ${path} (schema-invalid or incomplete)"; exit 1; }
if helm template check "${work}/unpacked/${name}" >/dev/null 2>&1; then
  echo "::error::the chart renders without ${path}: instanceName must stay required, with no default"; exit 1
fi
echo "render-values: ${path} is packaged and renders; the defaults alone still fail"
