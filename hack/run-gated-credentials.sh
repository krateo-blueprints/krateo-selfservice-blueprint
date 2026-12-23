#!/usr/bin/env bash
# Runs hack/kind-gated-credentials.sh against a PUBLISHED authn, on a disposable kind cluster that this script creates and deletes.
# Meant for a disposable machine: authn's Keycloak environment signs a made-up person in, and the scenario makes that person's credentials.
# Only lines that start with "SCN " or "cluster.sh:" are printed; the full log stays in a private directory that is deleted at the end.
#
#   usage: INSTALLER_DIR=<installer checkout> run-gated-credentials.sh <authn version> <human mark 0|1> <delegated mark 0|1> [<image digest or ->] [<tag of authn whose e2e environment is used, default the version>]
#   the marks say what that authn version is expected to put on a credential (1 or 0 for the person's mark and for the delegated mark)
# Needs kind, kubectl, helm, jq, openssl, curl, git, docker. Run from the repository root.
set -uo pipefail
set +x
export LC_ALL=C
umask 077
: "${INSTALLER_DIR:?}"
ver=${1:?authn version}; eh=${2:?}; ed=${3:?}; digest=${4:-}; e2etag=${5:-$ver}; [ "$digest" = - ] && digest=
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); name="gcred-$$"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$name" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
git clone -q --depth 1 --branch "$e2etag" https://github.com/krateo-platformops/authn "$work/authn" || { echo "cluster.sh: cannot get authn $e2etag"; exit 1; }
kind create cluster --name "$name" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s >/dev/null 2>&1 \
  || { echo "cluster.sh: kind create failed"; exit 1; }
res="${RESULTS_DIR:-$work}/gated-credentials-$ver.txt"; mkdir -p "$(dirname "$res")"
e2e="$work/authn/go/authn/hack/e2e/keycloak"
KUBECONFIG="$kc" NS=krateo-system WORKDIR="$work/w" AUTHN_VERSION="$ver" AUTHN_IMAGE_DIGEST="$digest" \
  SCENARIO="$repo/hack/kind-gated-credentials.sh" AUTHN_E2E="$e2e" GC_REPO="$repo" INSTALLER_DIR="$INSTALLER_DIR" \
  EXPECT_HUMAN_MARK="$eh" EXPECT_DELEG_MARK="$ed" GC_LABEL="authn-$ver" RESULTS="$res" \
  bash "$e2e/cluster.sh" > "$work/full.log" 2>&1
rc=$?
grep -E '^(SCN |cluster\.sh:)' "$work/full.log" || true
# when the scenario never started no credential exists yet, so the end of the log is safe to show
grep -q '^SCN ' "$work/full.log" || tail -15 "$work/full.log" | cut -c1-240
echo "SCN authn-$ver exit $rc"
exit "$rc"
