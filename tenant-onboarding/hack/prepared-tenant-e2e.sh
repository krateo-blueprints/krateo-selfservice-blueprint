#!/usr/bin/env bash
# Live proof that tenant-onboarding works for a tenant an administrator PREPARED: the namespace tenant-<user> exists before the
# user's first sign-in, made by hand with the labels and annotations the policy itself would write (plus the plan annotation).
# Disposable kind cluster, Kyverno chart 3.9.2 (app v1.19.2), the chart at its defaults but tenantGroups ["/tenants"].
#
#   KC=<kubeconfig of a disposable kind cluster> tenant-onboarding/hack/prepared-tenant-e2e.sh
#
# Needs kubectl, helm, jq. Refuses any cluster that is not a local kind cluster. Never reads a Secret's data: the session Secrets
# hold a placeholder, and only metadata is read. authn is not run: its Secrets are written as authn writes them (the first one
# annotations only, the sign-in one an UPDATE that adds labels, the groups annotation and data).
#   1 namespace by hand   2 annotations-only Secret: nothing   3 sign-in UPDATE: 4 objects, namespace untouched
#   4 namespace of somebody else: nothing   5 second sign-in and a background scan: nothing doubles, nothing breaks
#   6 control: no namespace beforehand, the policy creates it
#   7 the display name an administrator sets (krateo.io/display-name) survives another sign-in and a background scan, on a namespace the
#     policy created (tenant-bob) and on a prepared one (tenant-acme); and a customer cannot patch a Namespace (access review)
set -uo pipefail
KYVERNO_CHART="${KYVERNO_CHART:-3.9.2}"
: "${KC:?KC must point at the kubeconfig of a disposable kind cluster}"
here="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export HELM_CONFIG_HOME="$WORK/helm/config" HELM_CACHE_HOME="$WORK/helm/cache" HELM_DATA_HOME="$WORK/helm/data"
k() { kubectl --kubeconfig "$KC" "$@"; }
h() { helm --kubeconfig "$KC" "$@"; }
FAILS=0; T0=$(date +%s)
pass() { echo "PASS  [$(( $(date +%s) - T0 ))s] $*"; }
fail() { echo "FAIL  [$(( $(date +%s) - T0 ))s] $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
# waitFor <seconds> <command...>: prints how long it took
waitFor() { local t=$1 s; s=$(date +%s); shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && { WAITED=$(( $(date +%s) - s )); return 0; }; sleep 1; done; WAITED=$t; return 1; }

ctx="$(k config current-context 2>/dev/null || true)"
server="$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
case "$ctx" in kind-*) ;; *) echo "refusing: context '$ctx' is not a kind cluster"; exit 2;; esac
case "$server" in https://127.0.0.1:*|https://localhost:*|https://\[::1\]:*) ;; *) echo "refusing: API server '$server' is not local"; exit 2;; esac

uid() { k get "$@" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
four() { k -n "tenant-$1" get roles.rbac.authorization.k8s.io/tenant-composition-role rolebindings.rbac.authorization.k8s.io/tenant-composition-rolebinding \
           limitranges/tenant-default-requests resourcequotas/tenant-quota -o name 2>/dev/null | wc -l | tr -d ' '; }
complete() { [ "$(four "$1")" = 4 ]; }
gen() { k -n "tenant-$1" get roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas -o json 2>/dev/null \
          | jq -r '.items[] | select(.metadata.name|test("^tenant-")) | "\(.kind)/\(.metadata.name) \(.metadata.uid)"' | sort; }
# The namespace as the administrator made it: labels, annotations, UID. The Kyverno bookkeeping labels would show here.
nsmeta() { k get namespace "tenant-$1" -o json | jq -c '{uid:.metadata.uid, labels:(.metadata.labels|del(."kubernetes.io/metadata.name")), annotations:.metadata.annotations}'; }
claim='["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'
# The Secret before the first sign-in: annotations only.
secret_prepared() {
  k create -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/claim: '$claim'
type: Opaque
EOT
}
# The same Secret as authn updates it at the first sign-in (one UPDATE): labels, groups, data.
secret_signin() {
  k replace -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels:
    authn.krateo.io/principal: human
    authn.krateo.io/username-label: $1
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/claim: '$claim'
    authn.krateo.io/groups: "/tenants"
type: Opaque
stringData:
  kubeconfig: e2e-placeholder-not-a-credential
EOT
}
touch_login() { k -n krateo-system annotate secrets "$1-clientconfig" --overwrite "e2e.touch=$RANDOM-$(date +%s)" >/dev/null; }
dump() {
  echo "---- diagnostics ----"
  k get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus}{"\n"}' 2>&1 | head -5
  k -n kyverno get updaterequests.kyverno.io -o json 2>&1 | jq -r '.items[]? | "UpdateRequest \(.metadata.name) state=\(.status.state) message=\(.status.message)"' 2>&1 | head -20
  k -n kyverno logs deployments.apps/kyverno-background-controller --tail=60 2>&1 | cut -c1-400
}

step "0. Kyverno chart $KYVERNO_CHART and the chart tenant-onboarding with tenantGroups [/tenants]"
h upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$KYVERNO_CHART" -n kyverno \
  --create-namespace --set admissionController.replicas=1 --wait --timeout 10m > "$WORK/kyverno.log" 2>&1 \
  && pass "kyverno chart $KYVERNO_CHART installed" || { fail "kyverno install"; tail -20 "$WORK/kyverno.log"; exit 1; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$KC" || exit 1
k create namespace krateo-system >/dev/null
cp -R "$here" "$WORK/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$WORK/chart/Chart.yaml"; rm -rf "$WORK/chart/hack" "$WORK/chart/Chart.yaml.bak"
# Kyverno's policy-validation webhook can still refuse connections right after the chart reports Ready: retry the install.
ok=0; for _ in $(seq 1 12); do
  h upgrade --install tenant-onboarding "$WORK/chart" -n krateo-system --set-json 'tenantGroups=["/tenants"]' --wait --timeout 5m \
    > "$WORK/chart.log" 2>&1 && { ok=1; break; }; sleep 10; done
[ "$ok" = 1 ] && pass "chart installed" || { fail "chart install"; tail -20 "$WORK/chart.log"; exit 1; }
waitFor 240 sh -c "[ \"\$(kubectl --kubeconfig '$KC' get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)\" = true ]" \
  && pass "policy Ready after ${WAITED}s" || { fail "policy not Ready"; dump; exit 1; }
sleep 20   # webhook for a fresh policy is configured asynchronously

step "1. Namespace tenant-acme made by hand"
k apply -f - >/dev/null <<'EOT'
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-acme
  labels:
    krateo.io/tenant: "true"
    krateo.io/tenant-user: acme
  annotations:
    krateo.io/tenant-username: acme
    llm.krateo.io/plan: standard
EOT
before="$(nsmeta acme)"; echo "   $before"
expect "$(k get namespace tenant-acme -o jsonpath='{.metadata.annotations.llm\.krateo\.io/plan}')" standard "namespace made with plan=standard"

step "2. Secret acme-clientconfig, annotations only: nothing may be generated"
secret_prepared acme && pass "Secret created" || fail "Secret not created"
sleep 30
expect "$(four acme)" 0 "no object generated by the annotations-only Secret"
expect "$(nsmeta acme)" "$before" "namespace unchanged"

step "3. Sign-in: ONE update adds labels, groups, data"
S=$(date +%s); secret_signin acme && pass "Secret updated" || fail "update refused"
if waitFor 180 complete acme; then pass "Role, RoleBinding, LimitRange, ResourceQuota generated after ${WAITED}s"; else fail "objects not generated within 180s"; dump; fi
expect "$(four acme)" 4 "four objects in tenant-acme"
expect "$(nsmeta acme)" "$before" "namespace itself unchanged (same UID, plan=standard, no Kyverno labels)"
expect "$(k -n tenant-acme get rolebindings.rbac.authorization.k8s.io tenant-composition-rolebinding -o jsonpath='{.subjects[0].name}' 2>/dev/null)" acme "RoleBinding names the exact user"
gen acme > "$WORK/acme.gen1"

step "4. A namespace of SOMEBODY ELSE: nothing may be generated"
k apply -f - >/dev/null <<'EOT'
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-mallory
  labels:
    krateo.io/tenant: "true"
    krateo.io/tenant-user: somebody-else
  annotations:
    krateo.io/tenant-username: somebody-else
EOT
mbefore="$(nsmeta mallory)"
secret_prepared mallory; secret_signin mallory
sleep 45
expect "$(four mallory)" 0 "nothing generated into a namespace that names somebody else"
expect "$(nsmeta mallory)" "$mbefore" "that namespace unchanged"
touch_login mallory; sleep 20
expect "$(four mallory)" 0 "still nothing after another sign-in of that user"

step "5. Second sign-in, and a background scan"
touch_login acme; sleep 30
expect "$(four acme)" 4 "still four objects after a second sign-in"
gen acme > "$WORK/acme.gen2"
if diff -q "$WORK/acme.gen1" "$WORK/acme.gen2" >/dev/null; then pass "same four objects, same UIDs"; else fail "objects changed or doubled"; diff "$WORK/acme.gen1" "$WORK/acme.gen2"; fi
expect "$(nsmeta acme)" "$before" "namespace still unchanged"
# A background scan (generateExisting) runs when the policy is created or its spec changes (and hourly, which a test cannot wait for).
# Annotating the policy changes no spec: it is shown NOT to scan, so the restoring below is caused by the spec change.
k delete limitrange tenant-default-requests -n tenant-acme >/dev/null
k annotate generatingpolicies.policies.kyverno.io krateo-tenant-onboarding --overwrite "e2e.scan=$(date +%s)" >/dev/null
sleep 40
expect "$(four acme)" 3 "an annotation on the policy is no scan: the deleted LimitRange is still missing"
h upgrade tenant-onboarding "$WORK/chart" -n krateo-system --set-json 'tenantGroups=["/tenants","/other"]' --wait --timeout 5m >/dev/null 2>&1 \
  && pass "policy spec changed (a second tenant group)" || fail "helm upgrade"
if waitFor 180 complete acme; then pass "the scan regenerated the deleted LimitRange after ${WAITED}s"; else fail "scan did not restore the LimitRange"; dump; fi
sleep 15
expect "$(four acme)" 4 "four objects after the scan"
expect "$(nsmeta acme)" "$before" "namespace unchanged by the scan"
expect "$(four mallory)" 0 "scan generated nothing for somebody else's namespace"

step "6. Control: no namespace beforehand"
expect "$(k get namespace tenant-bob -o name 2>/dev/null)" "" "tenant-bob does not exist"
secret_prepared bob; sleep 15; secret_signin bob
if waitFor 180 complete bob; then pass "the policy created tenant-bob and its four objects after ${WAITED}s"; else fail "policy did not create tenant-bob"; dump; fi
expect "$(k get namespace tenant-bob -o jsonpath='{.metadata.labels.krateo\.io/tenant}{" "}{.metadata.annotations.krateo\.io/tenant-username}')" "true bob" "the policy wrote the tenant label and the username annotation"

step "7. The display name an administrator sets stays (annotation krateo.io/display-name, never written by the policy)"
expect "$(k get namespace tenant-bob -o jsonpath='{.metadata.annotations.krateo\.io/display-name}')" "" "the policy wrote no display name on tenant-bob"
k annotate namespace tenant-bob krateo.io/display-name="Bob & Sons" >/dev/null && pass "an administrator annotated tenant-bob (a namespace the policy created)" || fail "annotate tenant-bob"
k annotate namespace tenant-acme krateo.io/display-name="Acme S.p.A." >/dev/null && pass "an administrator annotated tenant-acme (a prepared namespace)" || fail "annotate tenant-acme"
bobuid="$(uid namespace tenant-bob)"
touch_login bob; touch_login acme; sleep 30
expect "$(k get namespace tenant-bob -o jsonpath='{.metadata.annotations.krateo\.io/display-name}')" "Bob & Sons" "tenant-bob keeps its display name after another sign-in"
expect "$(k get namespace tenant-acme -o jsonpath='{.metadata.annotations.krateo\.io/display-name}')" "Acme S.p.A." "tenant-acme keeps its display name after another sign-in"
# a spec change of the policy starts a background scan (generateExisting): the annotation survives that too
h upgrade tenant-onboarding "$WORK/chart" -n krateo-system --set-json 'tenantGroups=["/tenants","/other","/more"]' --wait --timeout 5m >/dev/null 2>&1 \
  && pass "policy spec changed again (a third tenant group): a background scan" || fail "helm upgrade (scan)"
k delete limitrange tenant-default-requests -n tenant-bob >/dev/null
if waitFor 180 complete bob; then pass "the scan ran (it restored the deleted LimitRange after ${WAITED}s)"; else fail "the scan did not run"; dump; fi
expect "$(k get namespace tenant-bob -o jsonpath='{.metadata.annotations.krateo\.io/display-name}')" "Bob & Sons" "tenant-bob keeps its display name after the scan"
expect "$(k get namespace tenant-acme -o jsonpath='{.metadata.annotations.krateo\.io/display-name}')" "Acme S.p.A." "tenant-acme keeps its display name after the scan"
expect "$(uid namespace tenant-bob)" "$bobuid" "tenant-bob is the same namespace (same UID)"
expect "$(k get namespace tenant-bob -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}')" bob "tenant-bob still names its user"
# Removing it is allowed and the policy does not put it back: after the next sign-in tenant-bob is back to its own name.
k annotate namespace tenant-bob krateo.io/display-name- >/dev/null && pass "an administrator removed the display name of tenant-bob" || fail "remove annotation"
touch_login bob; sleep 30
expect "$(k get namespace tenant-bob -o jsonpath='{.metadata.annotations.krateo\.io/display-name}')" "" "the policy did not restore a removed display name"
# WHO may write it: the tenant's own Role (generated above) gives no right on the cluster-scoped Namespace. One SubjectAccessReview per
# question (kubectl auth can-i, never --list), as the customer and, as the positive control, as a cluster administrator.
can() { k auth can-i "$@" 2>/dev/null || true; }
expect "$(can patch namespace/tenant-acme --as acme)" no "access review: the customer acme cannot patch its own Namespace"
expect "$(can update namespace/tenant-acme --as acme)" no "access review: the customer acme cannot update its own Namespace"
expect "$(can patch namespace/tenant-bob --as acme)" no "access review: acme cannot patch somebody else's Namespace"
expect "$(can create resourcequotas -n tenant-acme --as acme)" no "access review: acme cannot change its own quota either (the generated Role has no such right)"
expect "$(can patch namespace/tenant-acme --as admin-e2e --as-group system:masters)" yes "control: a cluster administrator can patch the Namespace"

echo; [ "$FAILS" = 0 ] && echo "ALL PASSED" || { echo "$FAILS FAILED"; dump; }
exit "$FAILS"
