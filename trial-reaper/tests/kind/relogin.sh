#!/usr/bin/env bash
# Live test of the re-login refusal policy (templates/relogin-policy.yaml) on a throw-away kind cluster with the real Kyverno
# the platform runs (chart 3.9.2 = v1.19.2). Run by .github/workflows/trial-reaper-relogin.yaml; locally inside one heavy slot.
# The cluster's life is inside this script (create, test, delete by exact name, trap); it writes only its own kubeconfig,
# every kubectl/helm call names it, and it never reads a Secret's content (the Secrets it creates are empty).
# Needs kind, kubectl, helm and docker on PATH. Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest).
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
kyverno_chart=3.9.2
cluster="relogin-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0
ok() { pass=$((pass + 1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"; K -n kyverno logs deploy/kyverno-admission-controller --tail=40 2>/dev/null || true; exit 1; }
MSG='The trial has expired. [krateo:trial-expired]'
CERT=client-certificate-data=ZmFicmljYXRlZA==   # a made-up string, never a real certificate

# Render with the toggle off: no policy object (offline, before any cluster).
cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
if H template trial-reaper "$work/chart" -f "$work/chart/ci/render-values.yaml" --set reloginPolicy.enabled=false 2>/dev/null | grep -q 'kind: ValidatingPolicy'; then die "reloginPolicy.enabled=false still renders a ValidatingPolicy"; fi
H template trial-reaper "$work/chart" -f "$work/chart/ci/render-values.yaml" 2>/dev/null | grep -q 'kind: ValidatingPolicy' || die "the policy is not rendered by default"
ok "reloginPolicy.enabled=false renders no ValidatingPolicy; the default renders one"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for i in kyverno kyvernopre background-controller; do
  img="reg.kyverno.io/kyverno/$i:v1.19.2"
  if docker image inspect "$img" >/dev/null 2>&1; then kind load docker-image "$img" --name "$cluster" >/dev/null; fi
done
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set reportsController.enabled=false --set admissionController.replicas=1
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
deadline=$((SECONDS + 180))
until K apply --dry-run=server -f - >/dev/null 2>"$work/probe.err" <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true", message: "probe"}]
YAML
do [ "$SECONDS" -lt "$deadline" ] || die "the Kyverno policy webhook did not answer within 180s: $(head -c 300 "$work/probe.err")"; sleep 2; done
ok "Kyverno policy webhook answers"

K create namespace krateo-system >/dev/null
# RBAC: can Kyverno's admission controller read the ledger BEFORE the chart adds anything?
sa=system:serviceaccount:kyverno:kyverno-admission-controller
echo "RBAC before the chart: get configmaps/trial-ledger in krateo-system as the admission controller = $(K auth can-i get configmaps/trial-ledger -n krateo-system --as="$sa" 2>&1 || true)"

# The chart's own render, applied: only the policy (and any grant) it ships. The reaper Deployment is not needed here.
H template trial-reaper "$work/chart" -f "$work/chart/ci/render-values.yaml" -s templates/relogin-policy.yaml > "$work/policy.yaml"
[ -s "$work/policy.yaml" ] || die "no policy rendered"
if [ -f "$here/templates/relogin-rbac.yaml" ]; then H template trial-reaper "$work/chart" -f "$work/chart/ci/render-values.yaml" -s templates/relogin-rbac.yaml -n krateo-system > "$work/rbac.yaml"; K apply -f "$work/rbac.yaml" >/dev/null; fi
K apply -f "$work/policy.yaml"
K wait --for=jsonpath='{.status.conditionStatus.ready}'=true validatingpolicy/tenant-trial-relogin --timeout=120s \
  || { K get validatingpolicy tenant-trial-relogin -o jsonpath='{.status}{"\n"}'; die "policy not ready"; }
echo "RBAC after the chart: get configmaps/trial-ledger = $(K auth can-i get configmaps/trial-ledger -n krateo-system --as="$sa" 2>&1 || true)"

secret() { K -n krateo-system create secret generic "$1" --from-literal="$CERT" 2>&1; }
# Admission webhooks for a new policy are configured asynchronously: wait until a refusal is served by a ledger entry,
# but first prove the no-ledger case (a missing ledger = ALLOW) on a settled webhook (give it a moment, then test).
sleep 20
out="$(secret zz-a-clientconfig)" || die "no ledger: zz-a-clientconfig was refused: $out"
ok "no ledger: zz-a-clientconfig allowed (resource.Get returns null on NotFound)"
echo "admission controller log for the missing ledger (excerpt):"; K -n kyverno logs deploy/kyverno-admission-controller --tail=200 2>/dev/null | grep -i -E 'trial-ledger|tenant-trial-relogin' | tail -3 | cut -c1-300 || true

K -n krateo-system create configmap trial-ledger --from-literal=zz-b="2026-01-02T00:00:00Z" --from-literal=zz-empty="" >/dev/null
out=""; for i in $(seq 30); do out="$(secret zz-b-clientconfig)" && { K -n krateo-system delete secret zz-b-clientconfig >/dev/null; sleep 2; continue; } || break; done
echo "$out" | grep -qF "$MSG" || die "zz-b-clientconfig was not denied with the message: $out"
echo "$out"
ok "planted positive: zz-b-clientconfig DENIED with: $MSG"
out="$(secret zz-c-clientconfig)" || die "control: zz-c-clientconfig was refused: $out"
ok "control: zz-c-clientconfig (not in the ledger) allowed"
out="$(secret zz-b-other)" || die "name filter: zz-b-other was refused: $out"
ok "name filter: zz-b-other (user in the ledger, name does not end with -clientconfig) allowed"
out="$(secret zz-empty-clientconfig)" || die "empty ledger value: zz-empty-clientconfig was refused: $out"
ok "empty ledger value: zz-empty-clientconfig allowed"
# Platform admin: a ledgered user whose write carries the admin group is never refused. The annotation is on the
# CREATE itself (authn writes it in the same request), so the Secret is created from a manifest.
K -n krateo-system patch configmap trial-ledger --type merge -p '{"data":{"zz-adm":"2026-01-02T00:00:00Z","zz-b":"2026-01-02T00:00:00Z"}}' >/dev/null
sleep 2
cat <<YAML | K apply -f - >/dev/null 2>"$work/adm.err" || die "ledgered admin zz-adm was refused: $(cat "$work/adm.err")"
apiVersion: v1
kind: Secret
metadata:
  name: zz-adm-clientconfig
  namespace: krateo-system
  annotations:
    authn.krateo.io/groups: "tenants\nadmins"
stringData:
  client-certificate-data: ZmFicmljYXRlZA==
YAML
ok "platform admin: a ledgered admin's clientconfig (groups tenants, admins) allowed"
# the same administrator as an identity source with full group paths sends it ("/admins", as on OVH): never refused either
K -n krateo-system patch configmap trial-ledger --type merge -p '{"data":{"zz-adm3":"2026-01-02T00:00:00Z"}}' >/dev/null
sleep 2
cat <<YAML | K apply -f - >/dev/null 2>"$work/adm3.err" || die "ledgered admin zz-adm3 (group /admins) was refused: $(cat "$work/adm3.err")"
apiVersion: v1
kind: Secret
metadata:
  name: zz-adm3-clientconfig
  namespace: krateo-system
  annotations:
    authn.krateo.io/groups: "tenants\n/admins"
stringData:
  client-certificate-data: ZmFicmljYXRlZA==
YAML
ok "platform admin with the full group path: a ledgered admin's clientconfig (groups tenants, /admins) allowed"
# The same user without the admin group is refused; and the expiry strip / unchanged updates are admitted, a new certificate is not.
K -n krateo-system patch configmap trial-ledger --type merge -p '{"data":{"zz-adm2":"2026-01-02T00:00:00Z"}}' >/dev/null
sleep 2
out="$(secret zz-adm2-clientconfig)" && die "ledgered non-admin zz-adm2 was admitted" || echo "$out" | grep -qF "$MSG" || die "non-admin zz-adm2: wrong message: $out"
ok "ledgered non-admin without the admin group: DENIED with the code marker"
K -n krateo-system create secret generic zz-strip-clientconfig --from-literal="$CERT" >/dev/null   # before the ledger entry applies
K -n krateo-system patch configmap trial-ledger --type merge -p '{"data":{"zz-strip":"2026-01-02T00:00:00Z"}}' >/dev/null
sleep 2
K -n krateo-system annotate secret zz-strip-clientconfig note=labels-only >/dev/null 2>"$work/e" || die "an update that adds no certificate was refused: $(cat "$work/e")"
ok "UPDATE that leaves the certificate as it is: allowed"
K -n krateo-system patch secret zz-strip-clientconfig --type json -p '[{"op":"remove","path":"/data/client-certificate-data"}]' >/dev/null 2>"$work/e" || die "the expiry strip was refused: $(cat "$work/e")"
ok "UPDATE that strips the certificate: allowed"
out="$(K -n krateo-system patch secret zz-strip-clientconfig --type merge -p '{"stringData":{"client-certificate-data":"bmV3LWNlcnQ="}}' 2>&1)" && die "a new certificate on a ledgered user's Secret was admitted"
echo "$out" | grep -qF "$MSG" || die "new certificate: wrong message: $out"
ok "UPDATE that writes a new certificate for a ledgered non-admin: DENIED with the code marker"
K create namespace zz-other >/dev/null
out="$(K -n zz-other create secret generic zz-b-clientconfig 2>&1)" || die "namespace filter: zz-b-clientconfig in another namespace was refused: $out"
ok "namespace filter: zz-b-clientconfig outside krateo-system allowed"
# Ledger without data, then removed again: allow.
K -n krateo-system create configmap trial-ledger-x --from-literal=a=b >/dev/null
K -n krateo-system patch configmap trial-ledger --type=json -p '[{"op":"remove","path":"/data"}]' >/dev/null
out="$(secret zz-b-clientconfig)" || die "ledger without data: zz-b-clientconfig was refused: $out"
ok "ledger with no data: zz-b-clientconfig allowed"
echo "# $pass passed"
