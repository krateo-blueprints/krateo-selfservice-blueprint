#!/usr/bin/env bash
# Shared by hack/crdgen-live.sh and hack/crdgen-cost-live.sh: the ONE place that checks the generator pin against the installer's
# core-provider dependency and builds core-provider's generator (hack/crdgen/main.go) at that pin. Source it; it expects ROOT-relative
# HACK, VERSION, WORK, log and die from the caller. crdgen_pin_check, then crdgen_build (sets GEN to the built binary).
crdgen_pin_check() {
log "pin: core-provider $VERSION"
if [ "${CRDGEN_SKIP_PIN_CHECK:-}" = 1 ]; then
  echo "skipped (CRDGEN_SKIP_PIN_CHECK=1)"
elif installer="$(curl -fsS --retry 3 https://raw.githubusercontent.com/krateo-platformops/installer/main/chart/Chart.yaml)"; then
  deployed="$(python3 -I -c '
import sys, yaml
d = yaml.safe_load(sys.stdin)
print(next((x["version"] for x in d.get("dependencies", []) if x["name"] == "core-provider"), ""))' <<<"$installer")"
  [ -n "$deployed" ] || die "the installer chart declares no core-provider dependency; the pin guard needs updating"
  [ "$deployed" = "$VERSION" ] || die "hack/crdgen/core-provider.version is $VERSION but the installer chart pins core-provider $deployed: set the file to $deployed (the generator must be the one the platform runs)"
  echo "matches the installer chart's core-provider dependency"
else
  die "cannot read the installer chart to check the pin (set CRDGEN_SKIP_PIN_CHECK=1 to skip)"
fi

}
crdgen_build() {
log "building core-provider's generator at $VERSION"
CP="${CORE_PROVIDER_DIR:-$WORK/core-provider}"
if [ -z "${CORE_PROVIDER_DIR:-}" ]; then
  git clone -q --depth 1 --branch "$VERSION" https://github.com/krateo-platformops/core-provider.git "$CP"
fi
[ "$(git -C "$CP" describe --tags --exact-match 2>/dev/null)" = "$VERSION" ] || die "$CP is not at tag $VERSION"
MOD="$CP/go/core-provider"
mkdir -p "$MOD/hack/blueprintcrd"
cp "$HACK/crdgen/main.go" "$MOD/hack/blueprintcrd/main.go"
(cd "$MOD" && go build -o "$WORK/crdgen" ./hack/blueprintcrd)
  GEN="$WORK/crdgen"
}
