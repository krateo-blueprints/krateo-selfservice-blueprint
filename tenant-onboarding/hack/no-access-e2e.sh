#!/usr/bin/env bash
# End to end on a DISPOSABLE kind cluster: tenant-onboarding and user-layouts generate nothing NEW for a person with no access (a trial
# ledger entry, or the label identity.krateo.io/access=none on the person's namespace), and change nothing for anybody else.
# Kyverno chart 3.9.2 (v1.19.2) with the platform values from saas. authn is not run: its session Secret is written as authn writes it.
# Never reads a Secret's data.   KUBECONFIG=<kind kubeconfig> tenant-onboarding/hack/no-access-e2e.sh
#   1-2  for each previous release in RELEASES (default 0.2.169 0.2.170): its charts give two people their tenant; this checkout replaces
#        them and a policy change with a scan runs: every existing object keeps its UID. A release that cannot be installed FAILS the
#        run (ALLOW_NO_PREV=1 skips it).
#   3    no ledger at all: a new person gets everything
#   4    ledger entry: a new person gets nothing; an administrator with an entry still gets everything; a person who already has a
#        tenant keeps it (nothing is deleted) but the layout access goes: removed by the layouts chart's clean-up policy, on its
#        schedule (set to one minute here). Control first: without that policy (gc.enabled=false) the binding of a person with a
#        ledger entry stays; then the chart as delivered is installed again and the binding (by UID) must be gone; the time is printed.
#   4b   the session Secret loses certificate and key after the person's namespace was deleted (and before it): with a ledger entry
#        nothing is generated, also after a policy change and a scan; the same sequence for a person with access generates the area
#   5    the label on the namespace: a sign-in gives nothing new, the onboarding binding deleted once stays gone, the layout binding is
#        removed by the clean-up policy and a further sign-in does not bring it back while the mark is there; saved layout stays
#   6    the label removed and a sign-in: everything is back
#   7    the ledger cannot be read (the background controller loses its ConfigMap reads): a new person gets nothing, existing objects keep
#        their UIDs; with the reads restored the new person gets the area
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$(cd "$here/.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export HELM_CONFIG_HOME="$WORK/helm/config" HELM_CACHE_HOME="$WORK/helm/cache" HELM_DATA_HOME="$WORK/helm/data"
k() { kubectl "$@"; }
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
RELEASES="${RELEASES:-0.2.169 0.2.170}"; LBL=identity.krateo.io/access; FAIL=0
claim='["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'
signin() { # signin <user> [groups]
  k apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/claim: '$claim'
    authn.krateo.io/groups: "${2:-/tenants}"
    e2e.touch: "$(date +%s)-$RANDOM"
type: Opaque
stringData: {kubeconfig: e2e-placeholder-not-a-credential}
EOT
}
signinCert() { # a session Secret WITH certificate and key (placeholders), as authn writes it at a sign-in
  k apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations: {authn.krateo.io/username: $1, authn.krateo.io/claim: '$claim', authn.krateo.io/groups: "/tenants"}
type: Opaque
stringData: {kubeconfig: e2e-placeholder-not-a-credential, client-certificate-data: cGxhY2Vob2xkZXI=, client-key-data: cGxhY2Vob2xkZXI=}
EOT
}
# what the clean-up writes after the ledger entry: certificate and key removed, the stripped marker set (an UPDATE of the Secret)
# the strip as the clean-up script writes it: the decision and the patch come from the script's own text (the lines between its
# BEGIN/END strip-patch markers), read from the Secret's uid, resourceVersion, username, claim, stripped-at and exact-usernames fields only
strip() {
  local tsv="$WORK/strip.tsv" py="$WORK/strip.py" script="$root/trial-reaper/files/trial-teardown.sh"
  k -n krateo-system get secret "$1-clientconfig" -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.resourceVersion}{"\t"}{.metadata.annotations.authn\.krateo\.io/username}{"\t"}{.metadata.annotations.authn\.krateo\.io/claim}{"\t"}{.metadata.annotations.authn\.krateo\.io/credential-stripped-at}{"\t"}{.metadata.labels.authn\.krateo\.io/username-label}' > "$tsv"
  sed -n "/BEGIN strip-patch/,/END strip-patch/p" "$script" | sed -n "/<<'PY'/,/^PY\$/p" | sed '1d;$d' > "$py"
  [ -s "$py" ] || { echo "   FAIL cannot extract the strip from $script"; FAIL=$((FAIL+1)); return 1; }
  local patch; patch="$(python3 "$py" "$tsv")"
  case "$patch" in noclaim|done|"") echo "   FAIL the clean-up's strip decided '$patch' for $1"; FAIL=$((FAIL+1)); return 1;; esac
  k -n krateo-system patch secret "$1-clientconfig" --type merge -p "$patch" >/dev/null
}
# a ledger entry for the person, then the Secret loses certificate and key and the namespace and the layout ConfigMap go: order "strip-first"
# changes the Secret before the namespace is deleted, order "strip-after" changes it after. With "none" as the third argument no entry is written.
endTrial() {
  if [ "${3:-}" = none ]; then :
  elif k -n krateo-system get configmap trial-ledger >/dev/null 2>&1; then
    k -n krateo-system patch configmap trial-ledger --type merge -p "{\"data\":{\"$1\":\"2026-12-22T10:00:00Z\"}}" >/dev/null
  else k -n krateo-system create configmap trial-ledger --from-literal="$1=2026-12-22T10:00:00Z" >/dev/null; fi
  [ "${2:-strip-first}" = strip-first ] && { strip "$1"; sleep 2; }
  k delete namespace "tenant-$1" --wait=true --timeout=120s >/dev/null 2>&1
  k -n krateo-user-layouts delete configmap "dashboard-$(hex "$1")" --ignore-not-found >/dev/null 2>&1
  [ "${2:-strip-first}" = strip-after ] && { sleep 5; strip "$1"; }
  return 0
}
area() { echo "ns=$(nsUid "$1") onboardingBinding=$(obRb "$1") layoutBinding=$(lyRb "$1") layoutConfigMap=$(lyCm "$1")"; }
hex() { printf '%s' "$1" | sha256sum | cut -c1-16; }
uidOf() { k "${@:2}" -o jsonpath='{.metadata.uid}' get "$1" 2>/dev/null | cut -c1-8; }
nsUid()  { k get ns "tenant-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
obRb()   { k -n "tenant-$1" get rolebinding tenant-composition-rolebinding -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
lyRb()   { k -n krateo-user-layouts get rolebinding "dashboard-$(hex "$1")" -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
lyCm()   { k -n krateo-user-layouts get configmap "dashboard-$(hex "$1")" -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
snap() { echo "$1: ns=$(nsUid "$1") onboardingBinding=$(obRb "$1") layoutBinding=$(lyRb "$1") layoutConfigMap=$(lyCm "$1")"; }
waitFor() { local s=$(date +%s); for _ in $(seq 1 "$1"); do [ -n "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 1; done; echo ">$1 s"; }
# waitGone <max seconds> <expression that prints the UID>: prints the seconds until the expression prints nothing
waitGone() { local s=$(date +%s); for _ in $(seq 1 $(( $1 / 2 ))); do [ -z "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 2; done; echo ">$1 s"; }
GCS='gc.schedule=*/1 * * * *'   # the layouts chart's clean-up policy sweeps every minute here (delivered default: every 5 minutes)
expect() { # expect <label> <got> <want>
  if [ "$2" = "$3" ]; then echo "   ok   $1: $2"; else echo "   FAIL $1: got '$2', want '$3'"; FAIL=$((FAIL+1)); fi; }
same() { if [ -n "$2" ] && [ "$2" = "$3" ]; then echo "   ok   $1 unchanged ($2)"; else echo "   FAIL $1: was '$2', now '$3'"; FAIL=$((FAIL+1)); fi; }
inst() { for _ in $(seq 1 12); do helm upgrade --install "$@" --wait --timeout 5m >"$WORK/inst.log" 2>&1 && return 0; sleep 10; done; tail -15 "$WORK/inst.log"; return 1; }
prep() { for c in tenant-onboarding user-layouts; do rm -rf "$2/$c"; cp -R "$1/$c" "$2/$c"; rm -rf "$2/$c/hack" "$2/$c/tests"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$2/$c/Chart.yaml"; rm -f "$2/$c/Chart.yaml.bak"; done; }

step "0. Kyverno 3.9.2 with the platform values from saas"
git clone -q --depth 1 --branch "${SAAS_TAG:-v0.7.18}" https://github.com/krateo-platformops/saas "$WORK/saas" 2>/dev/null || { echo "FAIL clone saas"; exit 2; }
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$WORK/saas/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$WORK/kyverno.log" 2>&1 || { tail -20 "$WORK/kyverno.log"; exit 2; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl || exit 1
k create namespace krateo-system >/dev/null
mkdir -p "$WORK/new"; prep "$root" "$WORK/new"
NOK=0
for REL in $RELEASES; do
  step "1. release $REL: two people sign in"
  helm uninstall tenant-onboarding user-layouts -n krateo-system >/dev/null 2>&1
  k delete ns tenant-acme tenant-ada --ignore-not-found --wait=true >/dev/null 2>&1
  k -n krateo-user-layouts delete configmap,role,rolebinding --all >/dev/null 2>&1
  rm -rf "$WORK/o" "$WORK/old"; mkdir -p "$WORK/o" "$WORK/old"
  if curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://codeload.github.com/krateo-blueprints/krateo-selfservice-blueprint/tar.gz/refs/tags/$REL" -o "$WORK/old.tgz" 2>/dev/null \
     && tar -xzf "$WORK/old.tgz" -C "$WORK/o" --strip-components=1 && prep "$WORK/o" "$WORK/old" \
     && inst tenant-onboarding "$WORK/old/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants"]' \
     && inst user-layouts "$WORK/old/user-layouts" -n krateo-system; then NOK=$((NOK+1))
  else
    if [ "${ALLOW_NO_PREV:-}" = 1 ]; then echo "NOTE release $REL not installed, skipped (ALLOW_NO_PREV=1)"; continue; fi
    echo "   FAIL release $REL could not be installed"; FAIL=$((FAIL+1)); continue
  fi
  sleep 25
  for u in acme ada; do signin "$u"; done
  for u in acme ada; do echo "   $u onboarding binding after $(waitFor 120 "\$(obRb $u)"), layout binding after $(waitFor 120 "\$(lyRb $u)")"; done
  sleep 10; for u in acme ada; do snap "$u"; done
  A_NS=$(nsUid acme); A_OB=$(obRb acme); A_LY=$(lyRb acme); A_CM=$(lyCm acme); D_NS=$(nsUid ada); D_OB=$(obRb ada); D_LY=$(lyRb ada)
  expect "the starting state exists: every object of both people" "$([ -n "$A_NS$A_OB$A_LY$A_CM$D_NS$D_OB$D_LY" ] && [ -n "$A_NS" ] && [ -n "$A_OB" ] && [ -n "$A_LY" ] && [ -n "$A_CM" ] && [ -n "$D_NS" ] && [ -n "$D_OB" ] && [ -n "$D_LY" ] && echo yes)" yes
  k -n krateo-user-layouts patch configmap "dashboard-$(hex acme)" --type merge -p '{"data":{"layout":"saved-by-acme"}}' >/dev/null
  step "2. replace release $REL by this checkout, then a policy change with a scan: nothing existing is replaced"
  inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants"]' || echo "WARN replacing onboarding failed"
  inst user-layouts "$WORK/new/user-layouts" -n krateo-system --set "$GCS" || echo "WARN replacing layouts failed"
  sleep 30
  inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants","/other"]' >/dev/null 2>&1 && echo "   spec changed (scan)"
  sleep 45
  same "from $REL: acme namespace" "$A_NS" "$(nsUid acme)"; same "from $REL: acme onboarding binding" "$A_OB" "$(obRb acme)"; same "from $REL: acme layout binding" "$A_LY" "$(lyRb acme)"; same "from $REL: acme layout ConfigMap" "$A_CM" "$(lyCm acme)"
  same "from $REL: ada namespace" "$D_NS" "$(nsUid ada)"; same "from $REL: ada onboarding binding" "$D_OB" "$(obRb ada)"; same "from $REL: ada layout binding" "$D_LY" "$(lyRb ada)"
  expect "from $REL: acme saved layout" "$(k -n krateo-user-layouts get configmap dashboard-$(hex acme) -o jsonpath='{.data.layout}')" saved-by-acme
  inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants"]' >/dev/null 2>&1
done
expect "every release was installed and replaced" "$NOK" "$(echo $RELEASES | wc -w | tr -d ' ')"
if [ "$NOK" = 0 ]; then
  inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants"]'; inst user-layouts "$WORK/new/user-layouts" -n krateo-system --set "$GCS"; sleep 25
  for u in acme ada; do signin "$u"; done; sleep 20
  A_NS=$(nsUid acme); D_NS=$(nsUid ada); D_OB=$(obRb ada); D_LY=$(lyRb ada)
  k -n krateo-user-layouts patch configmap "dashboard-$(hex acme)" --type merge -p '{"data":{"layout":"saved-by-acme"}}' >/dev/null
fi

step "3. NO ledger at all: a new person gets everything (default = access)"
echo "ledger present: $(k -n krateo-system get configmap trial-ledger -o name 2>&1 | head -1)"
signin bob; echo "   bob onboarding binding after $(waitFor 120 "\$(obRb bob)"), layout binding after $(waitFor 120 "\$(lyRb bob)")"; snap bob
expect "bob namespace exists" "$([ -n "$(nsUid bob)" ] && echo yes)" yes; expect "bob layout binding" "$([ -n "$(lyRb bob)" ] && echo yes)" yes

step "4. trial ledger with entries for eve (new), acme (has a tenant), root (administrator, new)"
# control first: the chart WITHOUT its clean-up policy, so that nothing but the generating policies acts
inst user-layouts "$WORK/new/user-layouts" -n krateo-system --set gc.enabled=false || echo "WARN user-layouts without the clean-up policy failed"
expect "control: the clean-up policy is not installed" "$(k get deletingpolicy krateo-user-layouts-gc -o name 2>/dev/null)" ""
A_LY4=$(lyRb acme)
# kubectl apply of a single-key ConfigMap replaces the data: write all three keys at once
k -n krateo-system create configmap trial-ledger --from-literal=eve=2026-12-22T10:00:00Z --from-literal=acme=2026-12-22T10:00:00Z --from-literal=root=2026-12-22T10:00:00Z --dry-run=client -o yaml | k apply -f - >/dev/null
signin eve; signin root '/tenants\n/admins'; signin acme; sleep 30
echo "   eve: $(snap eve)"; echo "   root (administrator): $(snap root)"; snap acme
expect "eve gets no namespace" "$(nsUid eve)" ""; expect "eve gets no layout binding" "$(lyRb eve)" ""
expect "administrator root still gets a namespace" "$([ -n "$(nsUid root)" ] && echo yes)" yes
expect "acme keeps the namespace (nothing is deleted)" "$(nsUid acme)" "$A_NS"
sleep 60
expect "control, without the clean-up policy: acme's layout binding stays (UID unchanged)" "$(lyRb acme)" "$A_LY4"
inst user-layouts "$WORK/new/user-layouts" -n krateo-system --set "$GCS" || echo "WARN user-layouts as delivered failed"
echo "   the clean-up policy is installed: $(k get deletingpolicy krateo-user-layouts-gc -o name 2>&1)"
echo "   acme layout binding (ledger entry) removed after $(waitGone 240 "\$(lyRb acme)"); last sweep $(k get deletingpolicy krateo-user-layouts-gc -o jsonpath='{.status.lastExecutionTime}' 2>/dev/null)"
expect "acme layout binding is removed by the clean-up policy (ledger entry)" "$(lyRb acme)" ""
signin acme; sleep 20
expect "a sign-in does not bring acme's layout binding back while the entry exists" "$(lyRb acme)" ""
expect "acme keeps the saved layout" "$(k -n krateo-user-layouts get configmap dashboard-$(hex acme) -o jsonpath='{.data.layout}')" saved-by-acme
k -n tenant-acme delete limitrange tenant-default-requests >/dev/null; signin acme; sleep 15
expect "acme: a deleted LimitRange is NOT regenerated while ledgered" "$(k -n tenant-acme get limitrange tenant-default-requests -o name 2>/dev/null)" ""
echo "-- re-approval: the entry is removed"
k -n krateo-system create configmap trial-ledger --from-literal=eve=2026-12-22T10:00:00Z --from-literal=root=2026-12-22T10:00:00Z --dry-run=client -o yaml | k apply -f - >/dev/null
signin acme; echo "   acme layout binding back after $(waitFor 60 "\$(lyRb acme)"), LimitRange back after $(waitFor 60 "\$(k -n tenant-acme get limitrange tenant-default-requests -o name 2>/dev/null)")"
k -n krateo-system delete configmap trial-ledger >/dev/null

step "4b. the session Secret loses certificate and key (an UPDATE), the namespace and the layout ConfigMap are deleted, with a ledger entry"
for u in fay gus; do signinCert "$u"; echo "   $u signed in, namespace after $(waitFor 120 "\$(nsUid $u)"), layout binding after $(waitFor 60 "\$(lyRb $u)")"; done
signinCert hal; echo "   hal (no ledger entry) signed in, namespace after $(waitFor 120 "\$(nsUid hal)")"; sleep 10
endTrial fay strip-first; endTrial gus strip-after; endTrial hal strip-after none; sleep 60
echo "   hal, a person with access, the same sequence and no entry: $(area hal)"
expect "control: a person with access gets the namespace generated" "$([ -n "$(nsUid hal)" ] && echo yes)" yes
expect "control: a person with access gets the onboarding binding" "$([ -n "$(obRb hal)" ] && echo yes)" yes
for u in fay gus; do echo "   $u 60 s later: $(area $u)"
  expect "$u: no namespace" "$(nsUid $u)" ""; expect "$u: no onboarding binding" "$(obRb $u)" ""
  expect "$u: no layout binding" "$(lyRb $u)" ""; expect "$u: no layout ConfigMap" "$(lyCm $u)" ""; done
inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants","/other"]' >/dev/null 2>&1; sleep 60
for u in fay gus; do echo "   $u after a policy change and scan: $(area $u)"
  expect "$u: still no namespace after a policy change and scan" "$(nsUid $u)" ""; expect "$u: still no layout binding" "$(lyRb $u)" ""; done
inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants"]' >/dev/null 2>&1
k -n krateo-system delete configmap trial-ledger --ignore-not-found >/dev/null

step "5. the mark on acme's namespace, and the onboarding binding deleted once"
k label ns tenant-acme "$LBL=none" --overwrite >/dev/null
k -n tenant-acme delete rolebinding tenant-composition-rolebinding >/dev/null
A_LY5=$(lyRb acme)
echo "   acme layout binding before the sign-in: ${A_LY5:-none}"
signin acme
echo "   acme layout binding (mark) removed after $(waitGone 240 "\$(lyRb acme)")"
expect "layout binding gone (mark on the namespace)" "$(lyRb acme)" ""
signin acme; sleep 25
expect "a sign-in does not bring the layout binding back while the mark is there" "$(lyRb acme)" ""
expect "onboarding binding stays gone after a sign-in" "$(obRb acme)" ""
k -n tenant-acme delete limitrange tenant-default-requests >/dev/null 2>&1; signin acme; sleep 10
expect "a deleted LimitRange is not regenerated while marked" "$(k -n tenant-acme get limitrange tenant-default-requests -o name 2>/dev/null)" ""
inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants","/other"]' >/dev/null 2>&1; sleep 40
expect "onboarding binding stays gone after a policy change and scan" "$(obRb acme)" ""
expect "the namespace and its UID are untouched" "$(nsUid acme)" "$A_NS"
expect "the saved layout is untouched" "$(k -n krateo-user-layouts get configmap dashboard-$(hex acme) -o jsonpath='{.data.layout}')" saved-by-acme
expect "ada (not marked) is untouched" "$(obRb ada)$(lyRb ada)" "$D_OB$D_LY"
echo "   a value other than none gives access:"; k label ns tenant-ada "$LBL=full" --overwrite >/dev/null; k -n tenant-ada delete rolebinding tenant-composition-rolebinding >/dev/null; signin ada; echo "   ada onboarding binding back after $(waitFor 60 "\$(obRb ada)")"; k label ns tenant-ada "$LBL-" >/dev/null

step "6. the mark removed, one sign-in"
k label ns tenant-acme "$LBL-" >/dev/null; signin acme
echo "   onboarding binding back after $(waitFor 60 "\$(obRb acme)"), layout binding back after $(waitFor 60 "\$(lyRb acme)")"; snap acme
expect "acme layout binding" "$([ -n "$(lyRb acme)" ] && echo yes)" yes; expect "acme onboarding binding" "$([ -n "$(obRb acme)" ] && echo yes)" yes

step "7. the ledger cannot be read (Kyverno's background controller loses every read of ConfigMaps): nothing is generated, nothing existing changes"
BG=system:serviceaccount:kyverno:kyverno-background-controller
canCm() { k auth can-i get configmaps -n krateo-system --as="$BG"; }
# control, the ledger is readable: a new person with a ledger of other people's entries gets the area
k -n krateo-system patch configmap trial-ledger --type merge -p '{"data":{"somebody":"2026-12-22T10:00:00Z"}}' >/dev/null 2>&1 || k -n krateo-system create configmap trial-ledger --from-literal=somebody=2026-12-22T10:00:00Z >/dev/null
signinCert kim; echo "   kim (ledger readable, no entry for kim): namespace after $(waitFor 60 "\$(nsUid kim)"), layout binding after $(waitFor 60 "\$(lyRb kim)")"
expect "control: with a readable ledger a new person gets the namespace" "$([ -n "$(nsUid kim)" ] && echo yes)" yes
expect "control: with a readable ledger a new person gets the layout binding" "$([ -n "$(lyRb kim)" ] && echo yes)" yes
K_NS=$(nsUid kim); K_OB=$(obRb kim); K_LY=$(lyRb kim); A_LY=$(lyRb acme); A_OB=$(obRb acme); A_NS=$(nsUid acme)
# remove every right to read ConfigMaps from the background controller (saved first, restored below)
mkdir -p "$WORK/roles"
# the ClusterRoles bound to the controller's service account, and those aggregated into it, that grant reads of ConfigMaps
{ k get clusterrolebinding -o json | python3 -c "
import json,sys
for b in json.load(sys.stdin)['items']:
    if any(s.get('kind')=='ServiceAccount' and s.get('name')=='kyverno-background-controller' for s in b.get('subjects') or []) and b['roleRef']['kind']=='ClusterRole': print(b['roleRef']['name'])"
  k get clusterrole -l rbac.kyverno.io/aggregate-to-background-controller=true -o name | sed 's#.*/##'; echo kyverno:background-controller:core; } | sort -u > "$WORK/roles/candidates"
: > "$WORK/roles/names"
while read -r n; do
  k get clusterrole "$n" -o json > "$WORK/roles/orig-$n.json" 2>/dev/null || continue
  python3 - "$WORK/roles/orig-$n.json" "$WORK/roles/new-$n.json" >> "$WORK/roles/names" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))
if r.get("aggregationRule"): sys.exit(0)
def reads(x): return "configmaps" in (x.get("resources") or []) and ("get" in (x.get("verbs") or []) or "*" in (x.get("verbs") or []))
if not any(reads(x) for x in r.get("rules") or []): sys.exit(0)
for x in r["rules"]:
    if "configmaps" in (x.get("resources") or []): x["resources"]=[y for y in x["resources"] if y!="configmaps"]
r["rules"]=[x for x in r["rules"] if x.get("resources") or x.get("nonResourceURLs")]
for f in ("resourceVersion","uid","creationTimestamp","managedFields"): r["metadata"].pop(f,None)
json.dump(r,open(sys.argv[2],"w")); print(r["metadata"]["name"])
PY
done < "$WORK/roles/candidates"
echo "   roles that grant ConfigMap reads: $(tr '\n' ' ' < "$WORK/roles/names")"
while read -r n; do k replace -f "$WORK/roles/new-$n.json" >/dev/null; done < "$WORK/roles/names"
# the binding of the built-in ClusterRole view (which reads ConfigMaps) to the controller is taken away too, and put back below
k get clusterrolebinding kyverno:background-controller:view -o json > "$WORK/roles/view-binding.json" 2>/dev/null && k delete clusterrolebinding kyverno:background-controller:view >/dev/null
sleep 5; echo "   the background controller may read ConfigMaps in krateo-system: $(canCm)"
if [ "$(canCm)" != no ]; then echo "   diagnostics: ClusterRoles with a rule on ConfigMaps or *, and who binds them to the controller"
  k get clusterrole -o json | python3 -c "
import json,sys
for r in json.load(sys.stdin)['items']:
    for x in r.get('rules') or []:
        if ('configmaps' in (x.get('resources') or []) or '*' in (x.get('resources') or [])) and ('get' in (x.get('verbs') or []) or '*' in (x.get('verbs') or [])) and '' in (x.get('apiGroups') or []) + ['']*('*' in (x.get('apiGroups') or [])):
            print('   ', r['metadata']['name'], 'aggregated' if r.get('aggregationRule') else '', json.dumps(x))" | grep -i "kyverno\|krateo" | cut -c1-220
  k get clusterrolebinding -o json | python3 -c "
import json,sys
for b in json.load(sys.stdin)['items']:
    if any(s.get('name')=='kyverno-background-controller' for s in b.get('subjects') or []): print('    bound:', b['metadata']['name'], '->', b['roleRef']['name'])"
fi
expect "the read is really gone" "$(canCm)" no
signinCert jo; sleep 40; echo "   jo (new, ledger unreadable): $(area jo)"
expect "unreadable ledger: a new person gets no namespace" "$(nsUid jo)" ""
expect "unreadable ledger: a new person gets no onboarding binding" "$(obRb jo)" ""
expect "unreadable ledger: a new person gets no layout binding" "$(lyRb jo)" ""
signin acme; signin kim; sleep 40
same "unreadable ledger: acme layout binding" "$A_LY" "$(lyRb acme)"; same "unreadable ledger: acme onboarding binding" "$A_OB" "$(obRb acme)"; same "unreadable ledger: acme namespace" "$A_NS" "$(nsUid acme)"
same "unreadable ledger: kim layout binding" "$K_LY" "$(lyRb kim)"; same "unreadable ledger: kim namespace" "$K_NS" "$(nsUid kim)"
# restore the roles and write jo's Secret once more: the read works again and jo gets the area
while read -r n; do python3 - "$WORK/roles/orig-$n.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))
for f in ("resourceVersion","uid","creationTimestamp","managedFields"): r["metadata"].pop(f,None)
json.dump(r,open(sys.argv[1],"w"))
PY
done < "$WORK/roles/names"
while read -r n; do k replace -f "$WORK/roles/orig-$n.json" >/dev/null; done < "$WORK/roles/names"
if [ -s "$WORK/roles/view-binding.json" ]; then python3 - "$WORK/roles/view-binding.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))
for f in ("resourceVersion","uid","creationTimestamp","managedFields"): r["metadata"].pop(f,None)
json.dump(r,open(sys.argv[1],"w"))
PY
k create -f "$WORK/roles/view-binding.json" >/dev/null; fi
sleep 5; expect "the read is back" "$(canCm)" yes
signin jo; echo "   jo, ledger readable again: namespace after $(waitFor 60 "\$(nsUid jo)")"
expect "readable again: the new person gets the namespace" "$([ -n "$(nsUid jo)" ] && echo yes)" yes
k -n krateo-system patch configmap trial-ledger --type merge -p '{"data":{"somebody":null}}' >/dev/null

step "8. a ledger entry with a value that is not a time (garbled) counts as an entry; an empty value and a ledger without data do not"
k -n krateo-system create configmap trial-ledger --from-literal=ned='%%not-a-time%%' --from-literal=oda= --dry-run=client -o yaml | k apply -f - >/dev/null
sleep 3
signinCert ned; signinCert oda; sleep 40
echo "   ned (garbled value): $(area ned)"; echo "   oda (empty value): $(area oda)"
expect "garbled value: no namespace" "$(nsUid ned)" ""; expect "garbled value: no onboarding binding" "$(obRb ned)" ""; expect "garbled value: no layout binding" "$(lyRb ned)" ""
expect "empty value: the namespace is generated" "$([ -n "$(nsUid oda)" ] && echo yes)" yes
k -n krateo-system delete configmap trial-ledger >/dev/null; k -n krateo-system create configmap trial-ledger >/dev/null; sleep 3
signinCert pia; sleep 40; echo "   pia (ledger without data): $(area pia)"
expect "ledger without data: the namespace is generated" "$([ -n "$(nsUid pia)" ] && echo yes)" yes
k -n krateo-system delete configmap trial-ledger --ignore-not-found >/dev/null

echo; [ "$FAIL" = 0 ] && echo "NO-ACCESS E2E: ALL EXPECTATIONS HELD" || echo "NO-ACCESS E2E: $FAIL FAILED"
exit $FAIL
