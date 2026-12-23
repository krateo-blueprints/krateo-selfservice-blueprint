#!/usr/bin/env bash
# Shared by the live scripts of this chart (kind-live.sh, kind-clickhouse.sh, kind-gone.sh): the pinned images and manifests, the
# PASS/FAIL counters, and the helpers that check a downloaded manifest against its pinned sha256 and pin every image by digest.
# Sourced, never run. The caller defines k (kubectl on its cluster) and S (its scratch directory) before calling install_operators.
NODE_IMAGE=mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# Everything below is pinned by version and by digest. A manifest is also pinned by the sha256 of the file.
CERT_MANAGER_URL=https://github.com/cert-manager/cert-manager/releases/download/v1.22.0/cert-manager.yaml
CERT_MANAGER_SHA=31988d40b809e2a07393c3fbcb954601bc262fb50e2c6bfb394f8acf57a348fd
CNPG_URL=https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.1/cnpg-1.30.1.yaml
CNPG_SHA=37237f145d8138256ea25ae830f87759255665ff08f8d552fdd8224a5ec032fb
PLUGIN_URL=https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml
PLUGIN_SHA=aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155
PG_IMAGE=ghcr.io/cloudnative-pg/postgresql:17.9-system-trixie@sha256:8fd8db26090e602458269741849e5c9cd7aff577a22af53c8a402c580fd1e729
JOB_IMAGE=mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
# image ref (as written in the manifest) -> digest
declare -A DIGEST=(
  [quay.io/jetstack/cert-manager-cainjector:v1.22.0]=bdadc8b553f396f148ad62586b573f8faf47a1e4fc4891114374e1ac387aa7ca
  [quay.io/jetstack/cert-manager-controller:v1.22.0]=cf1702d844d598bb53e8a4dd4effe4f841b3794859283f82fb8f450dd0e46802
  [quay.io/jetstack/cert-manager-webhook:v1.22.0]=22153db422d5069ee492b77d62891e4b8b9ab9dd11f18eaee0ff24d4af89ee5b
  [ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1]=923c267ec29636db3bee20f993d0ec4973fa22998e1adad37da79e4d32b5bc07
  [ghcr.io/cloudnative-pg/plugin-barman-cloud:v0.16.0]=6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882
)
SIDECAR_REF=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0
SIDECAR_DIGEST=c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0

CH_REPO=mirror.gcr.io/clickhouse/clickhouse-server
CH_TAG=26.3.82.2
CH_DIGEST=sha256:14849583f06e339de058ac85a111379dc45620c61e231106009a2efe1669532e
MINIO_IMAGE=cgr.dev/chainguard/minio:latest@sha256:c20251e189233dc49ed79646784d8ffa01ce5571f9a77754d2a53af0447ab904
MC_IMAGE=cgr.dev/chainguard/minio-client:latest@sha256:42e12600bb3c827e81f6d65edd19d1f627f781963c614061b8b00d4453b02a86

N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
ev() { echo "      evidence: $(echo "$*" | tr '\n' ' ' | cut -c1-1500)"; }
step() { echo; echo "== $* =="; }
check() { # description, actual, expected
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
has() { # description, text, fixed needle
  if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1 (no '$3' in: $(head -c 600 <<<"$2"))"; fi; }
hasnt() { # description, text, fixed needle; the text must be there, or "absent" would be true of nothing at all
  [ -n "$2" ] || { fail "$1 (nothing to look in: the text is empty, so this proves nothing)"; return; }
  if grep -qF -- "$3" <<<"$2"; then fail "$1 ('$3' is present)"; else pass "$1"; fi; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# fetch <url> <sha256> <file>: the file is checked against the pinned digest before anything uses it.
fetch() {
  curl -fsSL --retry 4 --retry-delay 3 -o "$3" "$1" || return 1
  [ "$(sha256 "$3")" = "$2" ] || { echo "sha256 of $1 is not the pinned $2"; return 1; }
}
# pin_images <file>: every image reference gets its digest; the file is refused if any `image:` is left without one.
pin_images() {
  local ref
  for ref in "${!DIGEST[@]}"; do sed -i.bak "s#${ref}\([\"' ]\|\$\)#${ref}@sha256:${DIGEST[$ref]}\1#g" "$1"; done
  rm -f "$1.bak"
  local bare; bare=$(grep -E "image:[[:space:]]+[\"']?[a-z0-9.-]+/" "$1" | grep -v '@sha256:' || true)
  [ -z "$bare" ] || { echo "an image in $1 is not pinned by digest: $bare"; return 1; }
}

waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }

# install_operators: cert-manager, CloudNativePG 1.30.1 and plugin-barman-cloud v0.16.0 on the cluster k points at.
install_operators() {
  step "cert-manager, CloudNativePG 1.30.1, plugin-barman-cloud v0.16.0 (every manifest checked against its pinned sha256, every image pinned by digest)"
  fetch "$CERT_MANAGER_URL" "$CERT_MANAGER_SHA" "$S/cert-manager.yaml" && pass "cert-manager manifest matches its pinned sha256" || { fail "cert-manager manifest"; exit 1; }
  pin_images "$S/cert-manager.yaml" && pass "cert-manager images are pinned by digest" || { fail "cert-manager images"; exit 1; }
  k apply -f "$S/cert-manager.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply cert-manager"; exit 1; }
  for d in cert-manager cert-manager-cainjector cert-manager-webhook; do k -n cert-manager rollout status "deploy/$d" --timeout=300s >/dev/null || { fail "$d not rolled out"; exit 1; }; done
  pass "cert-manager is up"

  fetch "$CNPG_URL" "$CNPG_SHA" "$S/cnpg.yaml" && pass "CloudNativePG 1.30.1 manifest matches its pinned sha256" || { fail "cnpg manifest"; exit 1; }
  pin_images "$S/cnpg.yaml" && pass "CloudNativePG images are pinned by digest" || { fail "cnpg images"; exit 1; }
  k apply --server-side -f "$S/cnpg.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply cnpg"; exit 1; }
  k -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s >/dev/null || { fail "cnpg not rolled out"; exit 1; }
  pass "CloudNativePG is up"

  fetch "$PLUGIN_URL" "$PLUGIN_SHA" "$S/plugin.yaml" && pass "plugin-barman-cloud v0.16.0 manifest matches its pinned sha256" || { fail "plugin manifest"; exit 1; }
  pin_images "$S/plugin.yaml" && pass "plugin image is pinned by digest" || { fail "plugin image"; exit 1; }
  # The sidecar the plugin injects into every Postgres pod is named in a Secret of the manifest: pin it by digest too.
  sidecar_b64=$(printf '%s' "$SIDECAR_REF@sha256:$SIDECAR_DIGEST" | base64 | tr -d '\n')
  yq -i "(select(.kind == \"Secret\" and .data.SIDECAR_IMAGE != null) | .data.SIDECAR_IMAGE) = \"$sidecar_b64\"" "$S/plugin.yaml"
  check "the sidecar image is pinned by digest" "$(yq 'select(.kind == "Secret" and .data.SIDECAR_IMAGE != null) | .data.SIDECAR_IMAGE' "$S/plugin.yaml" | base64 -d)" "$SIDECAR_REF@sha256:$SIDECAR_DIGEST"
  k apply -f "$S/plugin.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply plugin"; exit 1; }
  k -n cnpg-system rollout status deploy/barman-cloud --timeout=300s >/dev/null || { fail "plugin not rolled out"; exit 1; }
  pass "plugin-barman-cloud is up"
}
