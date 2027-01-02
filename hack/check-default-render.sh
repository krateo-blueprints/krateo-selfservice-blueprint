#!/usr/bin/env bash
# Every chart this repository publishes (each */Chart.yaml, the set .github/scripts/check-retracted-versions.py calls
# CHART_GLOBS; chart/ is one of them) must render with a bare `helm template` from its OWN default values. A chart whose
# values.yaml violates its own values.schema.json installs only for a caller who happens to supply the missing keys, and
# fails everyone else with a schema violation (blueprint-rollout 0.2.132 and 0.2.133 shipped like that).
#
# A chart that legitimately cannot render from defaults is listed in EXPECT_FAIL below with the exact message it must fail
# with. It is never skipped: the check fails if it renders after all, or fails with any other message. The outcome of every
# chart is printed, one line each.
#
# Usage: hack/check-default-render.sh [--self-test]     (run from the repository root; needs helm)
#   --self-test  plants a chart whose defaults violate its schema and requires this check to catch it.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
version="0.0.0-ci"

# chart dir -> the message a bare render must fail with. Each is the chart's own, documented refusal.
declare -A EXPECT_FAIL=(
  # instanceName has no default (hack/check-render-values.sh proves the same refusal against the packaged chart).
  [chart]="missing property 'instanceName'"
  # Set by selfservice-krateo from the platform settings; "no meaningful default, and the render fails without them"
  # (values.yaml). The message is the template's own.
  [child-parent-sso]="issuer is required"
  # Every identifier (the Secret Manager store and key, the GitHub App and installation IDs, the Secret and store names) has no
  # default, so the render fails naming the first missing one.
  [git-provider-token]="privateKeyStore.name is required"
  # org and the token Secret name have no default.
  [github-property-definitions]="org is required"
  # The PAM gateway's ServiceAccount name has no default: the chart renders no guess (values.yaml).
  [break-glass]="pamHop.serviceAccount.name is required"
  # The trial rules (default plan, length) have no default: a wrong silent value either ends tenants that should keep running or never
  # ends any (trial-reaper/values.yaml). The template's own guard refuses (no schema `required`: the schema is the composition CRD); the render gate and core-provider use the values files below.
  [trial-reaper]="trial.defaultPlan is required"
  # The team's name has no default: it names the team's namespace (tenant/values.yaml). A blueprint with a form, like chart/.
  [tenant]="missing property 'team'"
  # A test fixture whose defaults violate its own schema ON PURPOSE (its README); the portal's Register/Validate pages need it.
  [fixture-invalid-defaults]="missing property 'message'"
)

# chart dir -> the --kube-version its bare render needs (a chart whose Chart.yaml kubeVersion is above helm's default).
declare -A KUBE_VERSION=(
  # MutatingAdmissionPolicy is served only from Kubernetes 1.36 (Chart.yaml kubeVersion >=1.36.0-0).
  [tenant-placement]="1.36.0"
)

stage() { # <chart dir> -> staged copy path, CHART_VERSION stamped as the CI jobs do
  local dir="$1" dest="$work/$2"
  rm -rf "$dest"; mkdir -p "$work"; cp -R "$dir" "$dest"
  sed -i.bak "s/CHART_VERSION/$version/g" "$dest/Chart.yaml"; rm -f "$dest/Chart.yaml.bak"
  echo "$dest"
}

# Renders a staged chart and checks the outcome against its expectation. Prints one line. Returns 1 on a mismatch.
check_one() { # <label> <staged dir> <expected-message or empty> [extra helm args]
  local label="$1" dir="$2" want="$3"; shift 3
  local out rc=0
  out="$(helm template ci "$dir" "$@" 2>&1)" || rc=$?
  if [ -z "$want" ]; then
    if [ "$rc" -eq 0 ]; then echo "ok    $label: renders from its default values"; return 0; fi
    echo "::error::$label: does not render from its default values: $(printf '%s' "$out" | grep -v '^$' | head -3 | tr '\n' ' ')"; return 1
  fi
  if [ "$rc" -eq 0 ]; then
    echo "::error::$label: expected to fail with \"$want\" but rendered; drop it from EXPECT_FAIL"; return 1
  fi
  if printf '%s' "$out" | grep -qF -- "$want"; then echo "ok    $label: refuses with its documented message \"$want\""; return 0; fi
  echo "::error::$label: failed, but not with \"$want\": $(printf '%s' "$out" | grep -v '^$' | head -3 | tr '\n' ' ')"; return 1
}

run_all() { # <repo-relative chart dirs...>; echoes outcomes, returns 1 if any chart is wrong
  local fail=0 d s
  local -a kv
  for d in "$@"; do
    s="$(stage "$d" "$d")"
    kv=(); [ -z "${KUBE_VERSION[$d]:-}" ] || kv=(--kube-version "${KUBE_VERSION[$d]}")
    check_one "$d" "$s" "${EXPECT_FAIL[$d]:-}" ${kv[@]+"${kv[@]}"} || fail=1
    if [ "$d" = chart ]; then
      # The profile gate sits behind the schema. The preview values (chart/render-values.yaml) carry renderPreview, so a render with no cluster
      # (core-provider's image render) uses the stand-in profile and renders; the same values without the flag must refuse with the lookup
      # message; with the repo's shim (hack/profile-shim.sh, the way every offline render of chart/ is done) it renders.
      check_one "chart (render-values.yaml, no cluster)" "$s" "" -f "$s/render-values.yaml" || fail=1
      sed '/^renderPreview:/d' "$s/render-values.yaml" > "$s/no-preview.yaml"
      check_one "chart (render-values.yaml without renderPreview, no profile)" "$s" "is absent or empty" -f "$s/no-preview.yaml" || fail=1
      s="$(stage chart chart-shim)"
      bash hack/profile-shim.sh "$s" >/dev/null
      check_one "chart (render-values.yaml, profile shimmed)" "$s" "" -f "$s/render-values.yaml" || fail=1
    fi
  done
  # trial-reaper: the files that stand in for the missing defaults must render, and the one the package carries (core-provider's image
  # render, krateo.io/render-values) must equal the one the release gate reads (ci/render-values.yaml, kept out of the package).
  if [ -f trial-reaper/Chart.yaml ]; then
    s="$(stage trial-reaper trial-reaper-ci)"
    check_one "trial-reaper (ci/render-values.yaml)" "$s" "" -f trial-reaper/ci/render-values.yaml || fail=1
    check_one "trial-reaper (render-values.yaml, the package's)" "$s" "" -f "$s/render-values.yaml" || fail=1
    cmp -s trial-reaper/ci/render-values.yaml trial-reaper/render-values.yaml || { echo "::error::trial-reaper/render-values.yaml differs from ci/render-values.yaml"; fail=1; }
    helm show chart "$s" | grep -q 'krateo.io/render-values: render-values.yaml' || { echo "::error::trial-reaper/Chart.yaml lacks the krateo.io/render-values annotation"; fail=1; }
  fi
  # tenant: the same pair of files, for the same two readers.
  if [ -f tenant/Chart.yaml ]; then
    s="$(stage tenant tenant-ci)"
    check_one "tenant (ci/render-values.yaml)" "$s" "" -f tenant/ci/render-values.yaml || fail=1
    check_one "tenant (render-values.yaml, the package's)" "$s" "" -f "$s/render-values.yaml" || fail=1
    cmp -s tenant/ci/render-values.yaml tenant/render-values.yaml || { echo "::error::tenant/render-values.yaml differs from ci/render-values.yaml"; fail=1; }
    helm show chart "$s" | grep -q 'krateo.io/render-values: render-values.yaml' || { echo "::error::tenant/Chart.yaml lacks the krateo.io/render-values annotation"; fail=1; }
  fi
  # The profile chart ships the CR only; the CRD is the sibling child-platform-profile-crd, installed before it (chart-inspector
  # refuses a chart whose kind is not served yet). Neither may regress into the other.
  if [ -f child-platform-profile/Chart.yaml ] && [ -f child-platform-profile-crd/Chart.yaml ]; then
    local n
    n="$(helm template ci "$(stage child-platform-profile cpp-assert)" | grep -Ec '^[[:space:]]*"?kind"?:[[:space:]]*"?CustomResourceDefinition' || true)"
    if [ "$n" != 0 ]; then echo "::error::child-platform-profile renders $n CustomResourceDefinition(s); it must render none (the CRD is child-platform-profile-crd)"; fail=1
    else echo "ok    child-platform-profile renders no CustomResourceDefinition"; fi
    n="$(helm template ci "$(stage child-platform-profile-crd cppcrd-assert)" | grep -Ec '^[[:space:]]*"?kind"?:[[:space:]]*"?CustomResourceDefinition' || true)"
    if [ "$n" != 1 ]; then echo "::error::child-platform-profile-crd renders $n CustomResourceDefinition(s); it must render exactly one"; fail=1
    else echo "ok    child-platform-profile-crd renders exactly one CustomResourceDefinition"; fi
  else echo "::error::child-platform-profile and child-platform-profile-crd must both exist"; fail=1; fi
  return "$fail"
}

if [ "${1:-}" = "--self-test" ]; then
  # Planted control: a copy of fixture-valid-blueprint whose default for a required string is empty, against a schema that
  # refuses an empty string. The check must FAIL on it, and PASS on the unmodified original.
  s="$(stage fixture-valid-blueprint planted)"
  sed -i.bak 's/^message:.*/message: ""/' "$s/values.yaml"; rm -f "$s/values.yaml.bak"
  sed -i.bak 's/"description": "Text written into the ConfigMap."/"minLength": 1, "description": "Text written into the ConfigMap."/' "$s/values.schema.json"; rm -f "$s/values.schema.json.bak"
  grep -q '"minLength": 1' "$s/values.schema.json" || { echo "::error::self-test: the planted schema edit did not apply"; exit 1; }
  if check_one "planted (empty required string)" "$s" "" >/dev/null 2>&1; then
    echo "::error::self-test: a chart whose defaults violate its schema was NOT caught"; exit 1
  fi
  echo "ok    self-test: a chart with an empty required default is caught"
  s="$(stage fixture-valid-blueprint control)"
  check_one "control (unmodified fixture-valid-blueprint)" "$s" "" || { echo "::error::self-test: the control chart must pass"; exit 1; }
  exit 0
fi

dirs=()
for y in */Chart.yaml; do dirs+=("${y%/Chart.yaml}"); done
[ "${#dirs[@]}" -gt 0 ] || { echo "::error::no chart found"; exit 1; }
# A stale EXPECT_FAIL entry (a chart that was renamed or removed) must not linger silently.
for k in "${!EXPECT_FAIL[@]}"; do
  [ -f "$k/Chart.yaml" ] || { echo "::error::EXPECT_FAIL names $k, which is not a chart here"; exit 1; }
done
run_all "${dirs[@]}"
echo "checked ${#dirs[@]} charts"
