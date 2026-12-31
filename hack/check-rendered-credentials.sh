#!/usr/bin/env bash
# A credential must never sit in a CR spec, a values file or a ConfigMap. This renders every chart this repository publishes, as
# hack/check-default-render.sh does (the root chart from its preview values, which need no cluster), and scans every rendered object that
# is not a Secret for credential-shaped values (hack/check-rendered-credentials.py): a literal under a key that names a credential, or a
# string shaped like a known credential, including inside the YAML text a Vcluster CR carries (init manifests, installer values).
#
# A chart that cannot render here is listed in NOT_RENDERABLE with the reason; it is never skipped silently, and the check fails if a
# listed chart renders after all. hack/credentials-allowlist.txt lists accepted findings, one `Kind/name path` per line, each with a reason.
#
# Usage: hack/check-rendered-credentials.sh [--self-test]     (repository root; needs helm, python3, PyYAML)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; cd "$root"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
scan="$root/hack/check-rendered-credentials.py"
if [ "${1:-}" = "--self-test" ]; then exec python3 -I "$scan" --self-test; fi

declare -A NOT_RENDERABLE=(
  [child-parent-sso]="issuer is required"
  [git-provider-token]="privateKeyStore.name is required"
  [github-property-definitions]="org is required"
  [fixture-invalid-defaults]="missing property 'message'"
)
declare -A KUBE_VERSION=([tenant-placement]="1.36.0")
declare -A VALUES=([chart]="render-values.yaml" [break-glass]="ci/render-values.yaml" [backup-copy]="ci/jobs.yaml" [restore-check]="ci/render-values.yaml" [trial-reaper]="ci/render-values.yaml" [tenant]="render-values.yaml")

fail=0
for chartfile in */Chart.yaml; do
  d="$(dirname "$chartfile")"
  dest="$work/$d"; cp -R "$d" "$dest"
  find "$dest" -maxdepth 1 -type f \( -name Chart.yaml -o -name values.yaml -o -name 'compositiondefinition*.yaml' \) -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g; s/SOURCE_REF/ci/g' {} + ; find "$dest" -name '*.bak' -delete
  args=(); [ -z "${KUBE_VERSION[$d]:-}" ] || args+=(--kube-version "${KUBE_VERSION[$d]}")
  [ -z "${VALUES[$d]:-}" ] || args+=(-f "$dest/${VALUES[$d]}")
  rc=0; out="$(helm template ci "$dest" ${args[@]+"${args[@]}"} 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ -n "${NOT_RENDERABLE[$d]:-}" ] && grep -qF -- "${NOT_RENDERABLE[$d]}" <<<"$out"; then echo "skip  $d: needs values (\"${NOT_RENDERABLE[$d]}\")"; continue; fi
    echo "::error::$d: does not render: $(printf '%s' "$out" | head -3 | tr '\n' ' ')"; fail=1; continue
  fi
  [ -z "${NOT_RENDERABLE[$d]:-}" ] || { echo "::error::$d renders after all; drop it from NOT_RENDERABLE"; fail=1; continue; }
  if res="$(printf '%s\n' "$out" | python3 -I "$scan" --allow "$root/hack/credentials-allowlist.txt" 2>&1)"; then echo "ok    $d: $res"; else echo "$res"; echo "::error::$d: credential-shaped value in a non-Secret object"; fail=1; fi
done

# The root chart again, with the DEPRECATED childAdmin.password set the way a composition created before it was refused still carries it:
# the value is carried into one host Secret and must reach no other object (this is the render that would show a seed put back into the spec).
# (A Secret may hold it, so the Secret is not scanned; the Vcluster CR, which would carry a seeded copy, is.)
out="$(helm template ci "$work/chart" -f "$work/chart/render-values.yaml" --set childAdmin.password=legacy-value-not-real 2>&1)" || { echo "::error::chart with the legacy childAdmin.password does not render: $(printf '%s' "$out" | head -3 | tr '\n' ' ')"; exit 1; }
if res="$(printf '%s\n' "$out" | python3 -I "$scan" --allow "$root/hack/credentials-allowlist.txt" 2>&1)"; then echo "ok    chart (legacy childAdmin.password set): $res"; else echo "$res"; echo "::error::chart (legacy childAdmin.password set): credential-shaped value in a non-Secret object"; fail=1; fi
grep -q "$(printf %s legacy-value-not-real | base64)" <<<"$out" || { echo "::error::control: the legacy value was not carried at all (the render ignores it): this check would prove nothing"; fail=1; }
exit "$fail"
