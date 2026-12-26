#!/usr/bin/env bash
# On a disposable kind cluster (the current context): the mark of a tenant namespace cannot be set, changed or removed by a tenant,
# also when a role would let the request through (over-grant control), and the configured writers can.
#   CONTROL    without the guard the same control requests SUCCEED (so the refusals below prove the guard, not a missing right)
#   REFUSED    a requester with the right to write namespaces: create a namespace with the mark; set it on another; change it; remove it
#   ALLOWED    a configured writer user and a member of a configured writer group; any namespace without the mark by anybody who may
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
cp -R "$root/tenant-onboarding" "$tmp/chart"; sed -i.bak 's/CHART_VERSION/0.0.0/g' "$tmp/chart/Chart.yaml"
kubectl create clusterrole ns-writer --verb=create,update,patch,get --resource=namespaces >/dev/null || fail "role"
kubectl create clusterrolebinding ns-writer --clusterrole=ns-writer --user=tenant-alice --user=kyverno-writer --group=customer-admins >/dev/null || fail "binding"
T=(--as=tenant-alice)
ns() { echo "mark-$1-$$"; }
refused() { out="$("$@" 2>&1)" && fail "was accepted: $*"; case "$out" in *"marks a tenant namespace"*) echo "PASS refused by the guard: ${*: -2}";; *) fail "refused, but not by the guard: $out";; esac; }
accepted() { "$@" >/dev/null 2>&1 && echo "PASS accepted: ${*: -2}" || fail "refused: $*"; }
mk() { printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n%s\n' "$1" "$2" | kubectl apply --server-side --force-conflicts -f - "${@:3}"; }
echo "== CONTROL: no guard, the control requests succeed"
mk "$(ns c1)" '    krateo.io/tenant: "true"' "${T[@]}" >/dev/null 2>&1 || fail "control: the control create did not succeed without the guard"
echo "PASS control: a create with the mark succeeds without the guard"
helm template tenant-onboarding "$tmp/chart" -s templates/mark-guard.yaml --set tenantMark.guard.enabled=true --set enabled=true --set 'tenantMark.guard.writerUsers={kyverno-writer}' --set 'tenantMark.guard.writerGroups={customer-admins}' | kubectl apply -f - >/dev/null || fail "guard apply"
sleep 5
echo "== REFUSED"
refused mk "$(ns r1)" '    krateo.io/tenant: "true"' "${T[@]}"
kubectl create namespace "$(ns base)" >/dev/null; B="$(ns base)"
refused kubectl "${T[@]}" label namespace "$B" krateo.io/tenant=true
kubectl --as=kyverno-writer label namespace "$B" krateo.io/tenant=true >/dev/null || fail "label by the configured writer"
refused kubectl "${T[@]}" label namespace "$B" krateo.io/tenant=other --overwrite
refused kubectl "${T[@]}" label namespace "$B" krateo.io/tenant-
echo "== ALLOWED"
accepted kubectl "${T[@]}" label namespace "$B" other=1
accepted mk "$(ns a1)" '    other: "1"' "${T[@]}"
accepted kubectl --as=kyverno-writer label namespace "$B" krateo.io/tenant=true --overwrite
H=(--as=somebody --as-group=customer-admins)
accepted kubectl "${H[@]}" label namespace "$B" krateo.io/tenant-
echo "NOTE: the writers here are set by the script (user kyverno-writer, group customer-admins); the chart's defaults are Kyverno's background controller, system:masters and admins"
