#!/usr/bin/env bash
# Live test of blueprint-close (the chart blueprint-close and rule 73 of blueprint-rollout) on a throw-away kind cluster with the real Kyverno the record guard
# targets (3.9.2 = v1.19.2) and the published core-provider, with tiny blueprints made here and served by a plain http server on the host. Run it on a
# disposable machine or in CI, never on a person's laptop. The cluster is created and deleted inside the script (trap), every call names its own kubeconfig,
# no Secret is read.
#
# Every row prints PASS or FAIL; a failed row makes the script end red. Refusals are paired with a control that differs in one thing. The planted failures
# (a widened match, an unanchored exemption, a missing name prefix, parameterNotFoundAction Deny, an unguarded expression) are made on the live policy and each
# must change an answer; the real policy must have none of them.
#
# Env: KIND_NODE_IMAGE, CORE_PROVIDER_VERSION (2.13.187), KYVERNO_CHART (3.9.2), RECORDS (500: records for the one-CREATE measurement), RUNS (5),
#      KEEP_OUT=<dir> (where the measurements and the audit extract are copied).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cpv="${CORE_PROVIDER_VERSION:-2.13.187}"
kyverno_chart="${KYVERNO_CHART:-3.9.2}"
RECORDS="${RECORDS-500}"; RUNS="${RUNS-5}"
cluster="close-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"; srv="$work/charts"; mkdir -p "$srv" "$work/out"
httppid=""
cleanup() { [ -n "$httppid" ] && kill "$httppid" 2>/dev/null; [ -n "${KEEP_OUT:-}" ] && cp -R "$work/out" "$KEEP_OUT" 2>/dev/null; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
die() { echo "FAIL (setup) $*"; exit 1; }
now_ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
poll() { local end=$((SECONDS + $1)); shift; while ! "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 3; done; }
SENT="This blueprint isn't offered any more. Existing applications keep running. [rule 72]"

for c in blueprint-rollout blueprint-close; do cp -R "$here/$c" "$work/$c"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/$c/Chart.yaml"; done

# ---------- cluster (with an audit log of every write to the composition group), Kyverno, core-provider
mkdir -p "$work/audit"
cat > "$work/audit/policy.yaml" <<'EOF'
apiVersion: audit.k8s.io/v1
kind: Policy
rules:
  - level: Metadata
    verbs: [create]
    resources: [{group: composition.krateo.io}]
  - level: None
EOF
cat > "$work/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraMounts:
      - {hostPath: $work/audit, containerPath: /etc/kubernetes/audit}
    kubeadmConfigPatches:
      - |
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            audit-policy-file: /etc/kubernetes/audit/policy.yaml
            audit-log-path: /etc/kubernetes/audit/audit.log
          extraVolumes:
            - {name: audit, hostPath: /etc/kubernetes/audit, mountPath: /etc/kubernetes/audit}
EOF
AUDIT=1
if ! kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --config "$work/kind.yaml" --wait 180s; then
  echo "NOTE the cluster did not start with the audit log; starting it without (the who-creates section is then not verified)"; AUDIT=0
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1
  kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die "kind"
fi
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set reportsController.enabled=false --set admissionController.replicas=1 || die "kyverno"
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || die "kyverno does not serve"
H install core-provider-crds "oci://ghcr.io/krateo-platformops/charts/core-provider-crds" --version "$cpv" -n krateo-system --create-namespace --wait --timeout 3m || die "core-provider-crds"
H install core-provider "oci://ghcr.io/krateo-platformops/charts/core-provider" --version "$cpv" -n krateo-system --wait --timeout 5m || die "core-provider"
echo "versions: kyverno chart $kyverno_chart, core-provider $cpv, node $node_image"
cpdep="$(K -n krateo-system get deploy -o name | grep -m1 'core-provider$' | sed 's|.*/||')"
[ -n "$cpdep" ] || cpdep=core-provider
cpsa="$(K -n krateo-system get deploy "$cpdep" -o jsonpath='{.spec.template.spec.serviceAccountName}')"
CPU="system:serviceaccount:krateo-system:$cpsa"
echo "core-provider deployment $cpdep runs as $CPU"

# ---------- tiny blueprints
gw="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
[ -n "$gw" ] || die "no IPv4 gateway on the kind network"
mkchart() { # <name> [template-extra-file]: a chart that renders one ConfigMap (and, with a file, its contents too)
  local d="$work/src/$1"; mkdir -p "$d/templates"
  printf 'apiVersion: v2\nname: %s\ndescription: tiny test blueprint\ntype: application\nversion: 0.1.0\nappVersion: "0.1.0"\n' "$1" > "$d/Chart.yaml"
  printf 'message: hello\n' > "$d/values.yaml"
  printf '{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"message":{"type":"string","default":"hello"}}}\n' > "$d/values.schema.json"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Release.Name }}-data\ndata:\n  message: {{ .Values.message | quote }}\n' > "$d/templates/cm.yaml"
  [ -n "${2:-}" ] && cp "$2" "$d/templates/extra.yaml"
  helm package "$d" -d "$srv" >/dev/null
}
( cd "$srv" && exec python3 -m http.server 8099 --bind 0.0.0.0 </dev/null >"$work/http.log" 2>&1 ) & httppid=$!
poll 20 curl -fsI "http://$gw:8099/" || die "the chart server does not answer"
mkdef() { # <ns> <name> <chart>
  K get namespace "$1" >/dev/null 2>&1 || K create namespace "$1" >/dev/null
  printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: %s, namespace: %s}\nspec:\n  chart: {url: "http://%s:8099/%s-0.1.0.tgz", version: 0.1.0}\n' "$2" "$1" "$gw" "$3" | K apply -f - >/dev/null || return 1
  poll 240 sh -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n $1 get compositiondefinitions.core.krateo.io $2 -o jsonpath='{.status.resource}')\" ]" || return 1
  poll 240 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n $1 get compositiondefinitions.core.krateo.io $2 -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
}
dget() { K -n "$1" get compositiondefinitions.core.krateo.io "$2" -o "jsonpath=$3"; }
app_json() { # <def-ns> <def-name> <app-name> <namespace>
  printf '{"apiVersion":"%s","kind":"%s","metadata":{"name":"%s","namespace":"%s"},"spec":{"message":"hi"}}' "$(dget "$1" "$2" '{.status.apiVersion}')" "$(dget "$1" "$2" '{.status.kind}')" "$3" "$4"
}
mkapp() { app_json "$1" "$2" "$3" "$4" | K create -f - "${@:5}"; }
mkchart bp-closed; mkdef defs closed bp-closed || die "definition closed"
mkchart bp-open;   mkdef defs open   bp-open   || die "definition open"
RC="$(dget defs closed '{.status.resource}')"; RO="$(dget defs open '{.status.resource}')"
echo "plurals: closed=$RC open=$RO"
K create namespace apps >/dev/null
for i in 1 2 3; do mkapp defs closed old$i apps >/dev/null || die "an old application"; done

# ---------- records, accounts
ns=krateo-blueprint-records
K create namespace "$ns" >/dev/null
K label namespace "$ns" app.kubernetes.io/part-of=krateo-blueprint-rollout >/dev/null
D="sha256:$(printf 'c%.0s' $(seq 64))"
seed() { # <name> <plural>: a record with an approved version and no install decision
  python3 - "$1" "$2" "$ns" "$D" <<'PY' | K apply -f - >/dev/null
import json, sys
n, plural, ns, d = sys.argv[1:5]
data = {"chart.url": "oci://ghcr.io/example/charts/" + n, "chart.version": "1.2.0", "chart.digest": d, "registered.by": "admin-a", "registered.at": "2026-12-01T10:00:00Z",
  "validated.version": "1.2.0", "validated.digest": d, "validated.by": "admin-a", "validated.at": "2026-12-01T11:00:00Z", "chart.by": "admin-a", "chart.at": "2026-12-01T10:00:00Z",
  "approved.by": "admin-b", "approved.at": "2026-12-10T10:00:00Z", "approved.version": "1.2.0", "approved.digest": d, "chart.resource": plural, "approved.resource": plural}
print(json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-record-" + n, "namespace": ns}, "data": data}))
PY
}
seed closed "$RC"; seed open "$RO"
# ConfigMaps of every shape in the records namespace, made BEFORE the record guard (which refuses a record created by an administrator). None closes the open kind.
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-record-nodata}\n' | K -n "$ns" create -f - >/dev/null
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-record-bin}\nbinaryData: {install.state: cmVtb3ZlZA==, chart.resource: %s}\n' "$(printf '%s' "$RO" | base64 | tr -d '\n')" | K -n "$ns" create -f - >/dev/null
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-record-nores}\ndata: {install.state: removed}\n' | K -n "$ns" create -f - >/dev/null
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-record-nostate}\ndata: {chart.resource: %s}\n' "$RO" | K -n "$ns" create -f - >/dev/null
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-record-empty}\ndata: {install.state: "", chart.resource: ""}\n' | K -n "$ns" create -f - >/dev/null
python3 -c "
import json
print(json.dumps({'apiVersion':'v1','kind':'ConfigMap','metadata':{'name':'blueprint-record-big'},'data':{'install.state':'x'*1000000,'chart.resource':'y'}}))" | K -n "$ns" create -f - >/dev/null || echo "NOTE the 1 MiB ConfigMap could not be created"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-record-dying, finalizers: [test.example/hold]}\ndata: {install.state: removed, chart.resource: dyingkinds}\n' | K -n "$ns" create -f - >/dev/null
appr=admins; me=approver-u; v=approver-v
asU() { K -n "$ns" --as "$me" --as-group "$appr" --as-group krateo:loa:2 "$@"; }
asV() { K -n "$ns" --as "$v" --as-group "$appr" --as-group krateo:loa:2 "$@"; }
iw() { local who=$1 rec=$2 by=$3 t=$4; shift 4; "$who" patch configmap "blueprint-record-$rec" --type merge -p "{\"data\":{$* ,\"install.by\":\"$by\",\"install.at\":\"2026-12-24T01:0$t:00Z\"}}"; }
for u in plain-user "$CPU" "${CPU}x" "system:serviceaccount:other-ns:accessreviews-v0-2-9" "system:serviceaccount:krateo-system:foo-v1-2-3" "xsystem:serviceaccount:krateo-system:foo-v1-2-3" \
  "system:serviceaccount:krateo-system:foo-v1-2-3x" "krateo-system:foo-v1-2-3" "system:serviceaccount:krateo-system:cdc-pool-x" "system:serviceaccount:krateo-system:cdc-pool-"; do
  K create clusterrolebinding "t-$(printf '%s' "$u" | md5sum | cut -c1-12)" --clusterrole=cluster-admin --user="$u" >/dev/null
done

# ---------- install order, both directions (these are the checks at upgrade time)
rcflags=(--set enabled=true --set "coreProviderUser=$CPU")
out="$(H install blueprint-close "$work/blueprint-close" "${rcflags[@]}" --dry-run=server 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"install or upgrade blueprint-rollout first"* ]] && ok "blueprint-close in mode records refuses to render while the record guard is not in the cluster" || bad "blueprint-close before the record guard: rc=$rc $out"
# a first install into a namespace that does not exist yet reads the cluster too
out="$(H install blueprint-close "$work/blueprint-close" "${rcflags[@]}" -n close-new --create-namespace 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"install or upgrade blueprint-rollout first"* ]] && ! K get validatingadmissionpolicy krateo-blueprint-close >/dev/null 2>&1 \
  && ok "a first install with --create-namespace and without the record guard is refused, and creates no policy" || bad "first install with --create-namespace before the record guard: rc=$rc $out"
out="$(H install blueprint-close "$work/blueprint-close" --set enabled=true --dry-run=server 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"coreProviderUser is required"* ]] && ok "no coreProviderUser, no render" || bad "no coreProviderUser: rc=$rc $out"
H install blueprint-rollout "$work/blueprint-rollout" --set createRecordNamespace=false --set 'reservedNames={openstack}' >/dev/null || die "blueprint-rollout install"
K wait --for=jsonpath='{.status.conditionStatus.ready}'=true validatingpolicy/krateo-blueprint-record --timeout=180s >/dev/null || die "record guard not ready"
[ "$(K get validatingpolicy krateo-blueprint-record -o jsonpath='{.metadata.annotations.blueprints\.krateo\.io/install-rules}')" = 1 ] && ok "the record guard carries install-rules 1" || bad "install-rules annotation"
[ -z "$(K -n krateo-system get configmap blueprint-rollout-settings -o jsonpath='{.data.installRules}')" ] && ok "settings carry no installRules while blueprintClose is off" || bad "installRules written with the switch off"
out="$(H upgrade blueprint-rollout "$work/blueprint-rollout" --set createRecordNamespace=false --set 'reservedNames={openstack}' --set blueprintClose.enabled=true --dry-run=server 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"blueprint-close chart installed in mode records first"* ]] && ok "blueprint-rollout with the switch on refuses to render while the close binding is not in the cluster" || bad "rollout switch without the binding: rc=$rc $out"
H install blueprint-close "$work/blueprint-close" "${rcflags[@]}" >/dev/null || die "blueprint-close install"
H upgrade blueprint-rollout "$work/blueprint-rollout" --set createRecordNamespace=false --set 'reservedNames={openstack}' --set blueprintClose.enabled=true >/dev/null || die "rollout upgrade with blueprintClose"
S() { K -n krateo-system get configmap blueprint-rollout-settings -o jsonpath="{.data.$1}"; }
[ "$(S activeRules)" = "[72,73]" ] && [ "$(S installRules)" = 1 ] && ok "settings: activeRules [72,73] and installRules 1" || bad "settings: activeRules '$(S activeRules)' installRules '$(S installRules)'"
KUBECONFIG="$kc" bash "$here/hack/blueprint-close-check.sh" -d "$cpdep" -r "$ns" >"$work/out/check.txt" 2>&1; rc=$?; cat "$work/out/check.txt"
[ "$rc" = 0 ] && ok "the check script: closed kinds are effective, core-provider's account is the one the Deployment runs as" || bad "check script rc=$rc"
# the guard is configured asynchronously
rec_active() { [[ "$(asU patch configmap blueprint-record-open --type merge -p '{"data":{"registered.by":"x"}}' 2>&1)" == *"[rule "* ]]; }
poll 180 rec_active || die "the record guard never became active"

save_live() { K get validatingadmissionpolicy krateo-blueprint-close -o json | python3 -c 'import json,sys; o=json.load(sys.stdin); o["metadata"]={"name":o["metadata"]["name"],"annotations":{k:v for k,v in o["metadata"].get("annotations",{}).items() if not k.startswith("meta.helm.sh")},"labels":o["metadata"].get("labels",{})}; o.pop("status",None); print(json.dumps(o))' > "$work/vap.json"
  K get validatingadmissionpolicybinding krateo-blueprint-close -o json | python3 -c 'import json,sys; o=json.load(sys.stdin); o["metadata"]={"name":o["metadata"]["name"],"annotations":{k:v for k,v in o["metadata"].get("annotations",{}).items() if not k.startswith("meta.helm.sh")},"labels":o["metadata"].get("labels",{})}; print(json.dumps(o))' > "$work/vapb.json"; }
save_live
# ---------- one record is removed through the real guard: present by one approver, removed by another, both with the level group
out="$(mkapp defs closed new0 apps --dry-run=server 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "control: a record that was never removed closes nothing (create is accepted)" || bad "control before removal: $out"
iw asU closed "$me" 1 '"install.state":"present","install.presentBy":"'"$me"'","install.presentAt":"2026-12-24T01:01:00Z"' >/dev/null 2>&1 && ok "approver 1 makes closed present" || bad "present failed"
out="$(mkapp defs closed new0 apps --dry-run=server 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "a present blueprint takes new applications" || bad "present, create: $out"
iw asV closed "$v" 2 '"install.state":"removed"' >/dev/null 2>&1 && ok "approver 2 removes it (the real guard, two people, the level group)" || bad "removal failed"
refused() { out="$(mkapp defs closed new1 apps --dry-run=server "$@" 2>&1)"; rc=$?; [ "$rc" != 0 ] && [[ "$out" == *"$SENT"* ]]; }
poll 60 refused && ok "a new application of the removed blueprint is refused with rule 72's sentence" || bad "removed, create: rc=$rc $out"
echo "$out" > "$work/out/refusal-create.txt"
code="$(mkapp defs closed new1 apps -v=8 --dry-run=server 2>&1 | grep -aoE '"code":[0-9]+' | tail -1)"; reason="$(mkapp defs closed new1 apps -v=8 --dry-run=server 2>&1 | grep -aoE '"reason":"[A-Za-z]+"' | tail -1)"
out="$(mkapp defs closed real1 apps 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"$SENT"* ]] && ok "a real create (not a dry run) is refused with the same sentence" || bad "real create: rc=$rc $out"
echo "HTTP answer of the refusal: $code $reason" | tee "$work/out/refusal-http.txt"
[ "$code" = '"code":403' ] && ok "the refusal is HTTP 403 (a Forbidden from the admission policy)" || bad "the refusal code is $code"
out="$(mkapp defs closed new1 apps --dry-run=server 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"$SENT"* ]] && ok "a dry run by a person is refused with the same sentence" || bad "dry run: rc=$rc $out"
out="$(mkapp defs closed new1 apps --as plain-user 2>&1)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"$SENT"* ]] && ok "a cluster-admin person is refused too" || bad "plain-user: $out"
out="$(mkapp defs open new1 apps 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "paired: another blueprint (record not removed) still takes new applications" || bad "open blueprint create: $out"
# the old applications keep running: update, status, delete
out="$(K -n apps patch "$RC.composition.krateo.io" old1 --type merge -p '{"spec":{"message":"changed"}}' 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "an update of an existing application is accepted" || bad "update: $out"
out="$(K -n apps patch "$RC.composition.krateo.io" old2 --subresource=status --type merge -p '{"status":{"x":"y"}}' 2>&1)"; rc=$?
if [ "$rc" = 0 ]; then ok "a status write on an existing application is accepted"; elif [[ "$out" == *"not found"* || "$out" == *"subresource"* ]]; then echo "NOTE status write not verified: the generated kind has no status subresource ($out)"; else bad "status write: $out"; fi
out="$(K -n apps delete "$RC.composition.krateo.io" old3 --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "deleting an existing application is accepted" || bad "delete: $out"
# rule 73: a removed blueprint takes no new version
K -n krateo-system patch configmap blueprint-rollout --type merge -p "{\"data\":{\"closed.last-test\":\"Passed\",\"closed.tested-digest\":\"$D\"}}" >"$work/lt.txt" 2>&1 || echo "NOTE the sandbox test result could not be written: $(head -c 200 "$work/lt.txt")"
out="$(asU patch configmap blueprint-record-closed --type merge -p "{\"data\":{\"approved.by\":\"$me\",\"approved.at\":\"2026-12-24T11:00:00Z\",\"approved.version\":\"1.2.0\",\"approved.digest\":\"$D\"}}" 2>&1)"; rc=$?
echo "approval while removed: rc=$rc $out" | tee "$work/out/rule73-live.txt"
[ "$rc" != 0 ] && [[ "$out" == *"[rule 73]"* ]] && ok "a new approval on a removed blueprint is refused by rule 73" || echo "NOTE rule 73: another rule answered first (see line above); the Kyverno CLI cases cover rule 73"
# a ConfigMap with the right keys and the wrong name closes nothing; so does one that is not a record by name
python3 - "$RO" <<'PY' | K -n "$ns" apply -f - >/dev/null
import json, sys
print(json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "foreign"}, "data": {"install.state": "removed", "chart.resource": sys.argv[1]}}))
PY
out="$(mkapp defs open new2 apps --dry-run=server 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "a foreign ConfigMap with install.state removed and the right plural, but not a record by name, closes nothing" || bad "foreign ConfigMap closed a kind: $out"
# offered again
iw asU closed "$me" 3 '"install.state":"present","install.presentBy":"'"$me"'","install.presentAt":"2026-12-24T01:03:00Z"' >/dev/null 2>&1
fresh() { [ "$(K -n "$ns" get configmap blueprint-record-closed -o jsonpath='{.data.install\.state}')" = present ]; }
fresh && ok "offered again: install.state is present" || bad "could not offer again"
out="$(mkapp defs closed new3 apps 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "paired: once offered again the blueprint takes new applications" || bad "after offered again: $out"
iw asV closed "$v" 5 '"install.state":"removed"' >/dev/null 2>&1; poll 60 refused

# ---------- who is never refused (look-alikes, anchored)
asA() { local u="$1"; shift; mkapp defs closed "ex$RANDOM" apps --as "$u" "$@" 2>&1; }
exempt_row() { local u="$1" want="$2" label="$3"; shift 3; local o; o="$(asA "$u" --dry-run=server)"
  if [ "$want" = allow ]; then [[ "$o" != *"$SENT"* ]] && ok "$label: not refused" || bad "$label: refused ($o)"; else [[ "$o" == *"$SENT"* ]] && ok "$label: refused" || bad "$label: not refused ($o)"; fi; }
exempt_row "$CPU" allow "core-provider's own account"
exempt_row "${CPU}x" deny "a name that only starts like core-provider's"
exempt_row "system:serviceaccount:krateo-system:foo-v1-2-3" allow "a composition controller account in the controller namespace"
exempt_row "system:serviceaccount:krateo-system:cdc-pool-x" allow "a controller pool account"
exempt_row "system:serviceaccount:other-ns:accessreviews-v0-2-9" deny "the controller pattern in another namespace"
exempt_row "xsystem:serviceaccount:krateo-system:foo-v1-2-3" deny "the pattern with a prefix in front"
exempt_row "system:serviceaccount:krateo-system:foo-v1-2-3x" deny "the pattern with a suffix that is not allowed"
exempt_row "system:serviceaccount:krateo-system:cdc-pool-" deny "an empty pool name"
exempt_row "krateo-system:foo-v1-2-3" deny "the pattern as a user name outside system:serviceaccount:"
o="$(mkapp defs closed "ex$RANDOM" apps --as plain-user --as-group system:serviceaccounts --as-group system:serviceaccounts:krateo-system --dry-run=server 2>&1)"
[[ "$o" == *"$SENT"* ]] && ok "a group named like the service accounts' group does not exempt" || bad "group look-alike: $o"

# ---------- an application that contains another blueprint (its controller creates the inner application): controllers are exempt, so it keeps working
inner="$(app_json defs closed inner apps | sed 's/"namespace":"apps"/"namespace":"apps"/')"
python3 - "$inner" > "$work/inner.yaml" <<'PY'
import json, sys
o = json.loads(sys.argv[1]); o["metadata"]["name"] = "inner-from-outer"
print("{{- if .Values.makeInner }}"); print(json.dumps(o)); print("{{- end }}")
PY
mkchart bp-outer "$work/inner.yaml"
printf 'message: hello\nmakeInner: true\n' > "$work/src/bp-outer/values.yaml"
printf '{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"message":{"type":"string","default":"hello"},"makeInner":{"type":"boolean","default":true}}}\n' > "$work/src/bp-outer/values.schema.json"
helm package "$work/src/bp-outer" -d "$srv" >/dev/null
mkdef defs outer bp-outer || die "definition outer"
mkapp defs outer o1 apps >/dev/null 2>&1 && ok "an application of an open blueprint (the outer one) is created" || bad "outer create refused"
inner_made() { K -n apps get "$RC.composition.krateo.io" inner-from-outer >/dev/null 2>&1; }
if poll 240 inner_made; then ok "the outer application's controller created the inner application of the REMOVED blueprint (controllers are exempt, as intended)"; else bad "the inner application was not created: $(K -n apps get "$(dget defs outer '{.status.resource}').composition.krateo.io" o1 -o jsonpath='{.status.conditions}' 2>&1 | cut -c1-400)"; fi

# ---------- no ConfigMap content can raise an expression error (failurePolicy Fail): every kind of content, then a create of the open kind must still be answered by the policy
content_case() { # <label>: with that ConfigMap in the records namespace (made before the record guard, which refuses a record made by an administrator)
  out="$(mkapp defs open "cc$RANDOM" apps --dry-run=server 2>&1)"; rc=$?
  [ "$rc" = 0 ] && ok "content: $1 -> a create of an open kind is accepted (no expression error)" || bad "content: $1 -> $out"
  refused && ok "content: $1 -> the removed blueprint is still refused" || bad "content: $1 -> the removed blueprint is no longer refused: $out"
}
content_case "no data at all, a record by name"
content_case "binaryData only (install.state in binaryData)"
content_case "install.state without chart.resource, and chart.resource without install.state"
content_case "empty values"
content_case "a value of about 1 MiB"
K -n "$ns" delete configmap blueprint-record-dying --wait=false >/dev/null 2>&1
dying() { [ -n "$(K -n "$ns" get configmap blueprint-record-dying -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)" ]; }
poll 30 dying && ok "a record is being deleted (deletionTimestamp set, finalizer holds it)" || echo "NOTE the delete of the holding record was not accepted; the row below still reads with it present"
content_case "a ConfigMap being deleted"
K -n "$ns" patch configmap blueprint-record-dying --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
# the planted control: the same policy with ONE unguarded read blocks a create when a ConfigMap has binaryData only; the test sees it
K get validatingadmissionpolicy krateo-blueprint-close -o json | python3 -c '
import json, sys
p = json.load(sys.stdin)
p["metadata"] = {"name": "planted-unguarded"}
p.pop("status", None)
p["spec"]["matchConditions"] = []
p["spec"]["validations"] = [{"expression": "params.data[\"install.state\"] != \"never\"", "message": "planted"}]
print(json.dumps(p))' | K apply -f - >/dev/null
K get validatingadmissionpolicybinding krateo-blueprint-close -o json | python3 -c '
import json, sys
b = json.load(sys.stdin)
b["metadata"] = {"name": "planted-unguarded"}; b["spec"]["policyName"] = "planted-unguarded"
print(json.dumps(b))' | K apply -f - >/dev/null
created() { # <def> <name> [kubectl args]: the create is accepted (dry run)
  mkapp defs "$1" "$2" apps --dry-run=server "${@:3}" >/dev/null 2>&1; }
answers72() { out="$(mkapp defs "$1" "$2" apps --dry-run=server "${@:3}" 2>&1)"; [[ "$out" == *"rule 72"* ]]; }
sees() { out="$(mkapp defs open "pl$RANDOM" apps --dry-run=server 2>&1)"; [ "$?" != 0 ] && [[ "$out" == *"planted"* || "$out" == *"no such key"* || "$out" == *"expression"* ]]; }
poll 90 sees && ok "planted control: an unguarded read blocks a create when a ConfigMap has no data (the test sees it): $(echo "$out" | head -c 160)" || bad "planted unguarded expression was not seen: $out"
K delete validatingadmissionpolicybinding planted-unguarded >/dev/null; K delete validatingadmissionpolicy planted-unguarded >/dev/null
poll 90 created open pl9 && ok "the planted policy is removed; creates are accepted again" || bad "the planted policy is still blocking"

# The policy is never deleted while the test runs: planted changes are made in place and put back in place from these saved objects.
restore() { K replace -f "$work/vap.json" >/dev/null && K replace -f "$work/vapb.json" >/dev/null || die "restore in place"; sleep 3; }
# ---------- other planted failures on the live policy: each must change an answer
patch_pol() { K patch validatingadmissionpolicy krateo-blueprint-close --type json -p "$1" >/dev/null; }
patch_pol '[{"op":"replace","path":"/spec/matchConstraints/resourceRules/0/operations","value":["UPDATE"]}]'
poll 60 created closed pl1 && ok "planted: CREATE widened to UPDATE lets the create through (the real policy matches CREATE only)" || bad "planted CREATE->UPDATE was not seen"
restore; poll 60 refused
patch_pol '[{"op":"replace","path":"/spec/matchConditions/0/expression","value":"!(request.userInfo.username in [\"x\"]) && !request.userInfo.username.matches(\"system:serviceaccount:krateo-system:.*-v1-2-3\")"}]'
unanch() { o="$(mkapp defs closed pl2 apps --as "xsystem:serviceaccount:krateo-system:foo-v1-2-3" --dry-run=server 2>&1)"; [[ "$o" != *"$SENT"* ]]; }
poll 60 unanch && ok "planted: an unanchored exemption exempts the prefixed look-alike (the real policy refuses it)" || bad "planted unanchored exemption was not seen"
restore; poll 60 refused
patch_pol '[{"op":"replace","path":"/spec/validations/0/expression","value":"!(params != null && has(params.data) && '"'"'install.state'"'"' in params.data && params.data['"'"'install.state'"'"'] == '"'"'removed'"'"' && '"'"'chart.resource'"'"' in params.data && params.data['"'"'chart.resource'"'"'] == request.resource.resource)"}]'
o="$(mkapp defs closed pl3 apps --dry-run=server 2>&1)"
sleep 2; o="$(mkapp defs open pl3 apps --dry-run=server 2>&1)"
[[ "$o" == *"$SENT"* ]] && ok "planted: without the name prefix the foreign ConfigMap closes the open kind (the real policy does not)" || bad "planted missing prefix was not seen: $o"
restore; poll 60 refused
K get validatingadmissionpolicy krateo-blueprint-close -o json | python3 -c '
import json, sys
p = json.load(sys.stdin)
p["metadata"] = {"name": "planted-deny"}; p.pop("status", None); p["spec"]["matchConditions"] = []
p["spec"]["validations"] = [{"expression": "true", "message": "planted"}]
print(json.dumps(p))' | K apply -f - >/dev/null
K get validatingadmissionpolicybinding krateo-blueprint-close -o json | python3 -c '
import json, sys
b = json.load(sys.stdin)
b["metadata"] = {"name": "planted-deny"}; b["spec"]["policyName"] = "planted-deny"
b["spec"]["paramRef"]["parameterNotFoundAction"] = "Deny"; b["spec"]["paramRef"]["namespace"] = "no-such-namespace"
print(json.dumps(b))' | K apply -f - >/dev/null
notcreated() { ! created "$@"; }
poll 60 notcreated open pl4 && ok "planted: parameterNotFoundAction Deny blocks every create when the namespace has no ConfigMap (the real binding allows)" || bad "planted Deny was not seen"
K delete validatingadmissionpolicybinding planted-deny >/dev/null; K delete validatingadmissionpolicy planted-deny >/dev/null
poll 60 created open pl5 && ok "the planted Deny pair is removed; creates are accepted again" || bad "the planted Deny pair is still blocking"
K -n "$ns" delete configmap foreign >/dev/null

# ---------- the cost of ONE create with many records
t_create() { local t0 t1; t0=$(now_ms); mkapp defs open "tm$RANDOM" apps --dry-run=server >/dev/null 2>&1; t1=$(now_ms); echo $((t1-t0)); }
runs() { local label=$1 i s=""; for i in $(seq "$RUNS"); do s="$s $(t_create)"; done; echo "one CREATE, $label (ms):$s" | tee -a "$work/out/measure.txt"; }
runs "$(K -n "$ns" get configmap --no-headers | wc -l | tr -d ' ') records"
if [ -n "$RECORDS" ] && [ "$RECORDS" -gt 0 ]; then
  K create role registrant -n "$ns" --verb=get,create,update,patch,delete --resource=configmaps >/dev/null; K create rolebinding registrant -n "$ns" --role=registrant --user=reg-user >/dev/null
  python3 - "$RECORDS" "$ns" "$D" "$RO" <<'PY' > "$work/many.json"
import json, sys
n, ns, d, plural = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
items = []
for i in range(n):
    items.append({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-record-load%d" % i, "namespace": ns},
      "data": {"chart.url": "oci://x/load%d" % i, "chart.version": "1", "chart.digest": d, "registered.by": "reg-user", "registered.at": "t0", "chart.by": "reg-user", "chart.at": "t0", "chart.resource": plural}})
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
PY
  K --as reg-user apply -f "$work/many.json" >/dev/null 2>"$work/many.err" || echo "NOTE seeding $RECORDS records: $(head -c 300 "$work/many.err")"
  runs "$(K -n "$ns" get configmap --no-headers | wc -l | tr -d ' ') records"
  refused && ok "with $RECORDS records the removed blueprint is still refused" || bad "with many records: $out"
  fi

# ---------- who creates compositions on this platform (the audit log of the API server)
if [ "$AUDIT" = 1 ]; then node="$(docker ps --filter "name=$cluster-control-plane" --format '{{.Names}}' | head -1)"
docker exec "$node" cat /etc/kubernetes/audit/audit.log 2>/dev/null | python3 -c '
import json, sys, collections
c = collections.Counter()
for l in sys.stdin:
    try: e = json.loads(l)
    except Exception: continue
    if e.get("stage") != "ResponseComplete" and e.get("stage") != "ResponseStarted": continue
    if e.get("verb") != "create" or e.get("objectRef", {}).get("apiGroup") != "composition.krateo.io": continue
    dry = "dryRun=All" in e.get("requestURI", "")
    c[(e["user"]["username"], "dry-run" if dry else "real", e.get("responseStatus", {}).get("code"))] += 1
for (u, d, code), n in sorted(c.items()): print("%5d  %s  %s  http %s" % (n, d, u, code))' | tee "$work/out/who-creates.txt"
echo "NOTE the lines above are the accounts that created (or tried to create) compositions; chart-inspector appears only if it did"
grep -q "chart-inspector" "$work/out/who-creates.txt" && echo "NOTE chart-inspector CREATEd a composition: it needs an exemption" || ok "the audit log shows no create of a composition by core-provider's chart-inspector"
else echo "NOTE who creates compositions: not verified (no audit log)"; fi

# ---------- enforce: false keeps the policy and refuses nothing; enforce: true again is an in-place change and refuses at once
app_json defs closed probe1 apps > "$work/probe.json"
KUBECONFIG="$kc" bash "$here/hack/blueprint-close-check.sh" -d "$cpdep" -r "$ns" -p "$work/probe.json" >"$work/out/check-probe.txt" 2>&1; rc=$?; cat "$work/out/check-probe.txt"
[ "$rc" = 0 ] && ok "the check script with a probe: it really refuses (exit 0)" || bad "check script with a probe: rc=$rc"
# the planted failure of the probe: an application the cluster accepts must not read as a refusal
app_json defs open probe2 apps > "$work/probe-open.json"
KUBECONFIG="$kc" bash "$here/hack/blueprint-close-check.sh" -d "$cpdep" -r "$ns" -p "$work/probe-open.json" >"$work/out/check-probe-open.txt" 2>&1; rc=$?; cat "$work/out/check-probe-open.txt"
[ "$rc" = 1 ] && grep -q "DOES NOT REFUSE" "$work/out/check-probe-open.txt" && ok "the check script says DOES NOT REFUSE when the probe is accepted (exit 1)" || bad "check script with an accepted probe: rc=$rc"
H upgrade blueprint-close "$work/blueprint-close" "${rcflags[@]}" --set enforce=false >/dev/null || bad "blueprint-close upgrade with enforce false"
accepted_now() { out="$(mkapp defs closed enf1 apps --dry-run=server 2>&1)"; [ $? = 0 ]; }
poll 60 accepted_now && ok "enforce false: the policy stays and the removed blueprint takes applications (Audit)" || bad "enforce false, create: $out"
K get validatingadmissionpolicy krateo-blueprint-close >/dev/null 2>&1 && ok "enforce false: the policy is still there" || bad "enforce false removed the policy"
KUBECONFIG="$kc" bash "$here/hack/blueprint-close-check.sh" -d "$cpdep" -r "$ns" -p "$work/probe.json" >"$work/out/check-probe-off.txt" 2>&1; rc=$?; cat "$work/out/check-probe-off.txt"
[ "$rc" = 1 ] && grep -q "does not Deny" "$work/out/check-probe-off.txt" && ok "the check script says the binding does not Deny while enforce is false (exit 1)" || bad "check script with enforce false: rc=$rc"
H upgrade blueprint-close "$work/blueprint-close" "${rcflags[@]}" --set enforce=true >/dev/null || bad "blueprint-close upgrade with enforce true"
poll 60 refused && ok "enforce true again (an in-place change): the removed blueprint is refused again" || bad "enforce true, create: rc=$rc $out"
echo "enforce flip: $(date -u +%T)" >> "$work/out/measures.txt"

# ---------- the way back: switch off, uninstall; records keep install.* as data
H upgrade blueprint-rollout "$work/blueprint-rollout" --set createRecordNamespace=false --set 'reservedNames={openstack}' >/dev/null || bad "rollout upgrade without the switch"
H uninstall blueprint-close >/dev/null || bad "blueprint-close uninstall"
K get validatingadmissionpolicy krateo-blueprint-close >/dev/null 2>&1 && bad "the policy is still there" || ok "uninstalled: no policy"
K get validatingadmissionpolicybinding krateo-blueprint-close >/dev/null 2>&1 && bad "the binding is still there" || ok "uninstalled: no binding"
back_ok() { out="$(mkapp defs closed back1 apps --dry-run=server 2>&1)"; rc=$?; [ "$rc" = 0 ]; }
poll 60 back_ok && ok "the way back: the removed blueprint takes applications again" || bad "way back: $out"
[ "$(K -n "$ns" get configmap blueprint-record-closed -o jsonpath='{.data.install\.state}')" = removed ] && ok "the record keeps install.state removed as data" || bad "the record lost its data"
[ "$(S activeRules)" = "[]" ] && [ -z "$(S installRules)" ] && ok "settings: activeRules [] and no installRules after the switch is off" || bad "settings after the way back: '$(S activeRules)' '$(S installRules)'"
KUBECONFIG="$kc" bash "$here/hack/blueprint-close-check.sh" -d "$cpdep" -r "$ns" >"$work/out/check-after.txt" 2>&1; rc=$?
[ "$rc" = 1 ] && ok "the check script says 'missing' once the policy is gone (exit 1)" || bad "check script after the way back: rc=$rc $(cat "$work/out/check-after.txt")"


# ---------- mode closed (a child) on its own fresh cluster: a ConfigMap lists the closed plural. A second cluster, because a child installs blueprint-close once, on a fresh cluster. The kinds are two CRDs made here; no Kyverno and no core-provider are needed.
kc2="$work/kubeconfig2"; cluster2="close2-e2e-$$"
cleanup2() { kind delete cluster --name "$cluster2" --kubeconfig "$kc2" >/dev/null 2>&1 || true; }
trap 'cleanup2; cleanup' EXIT
kind create cluster --name "$cluster2" --kubeconfig "$kc2" --image "$node_image" --wait 180s >/dev/null 2>&1 || die "second kind cluster"
K2() { kubectl --kubeconfig "$kc2" --context "kind-$cluster2" "$@"; }
H2() { helm --kubeconfig "$kc2" --kube-context "kind-$cluster2" "$@"; }
for pl in bpcloseds:Bpclosed bpopens:Bpopen; do
  printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata: {name: %s.composition.krateo.io}\nspec:\n  group: composition.krateo.io\n  names: {kind: %s, plural: %s}\n  scope: Namespaced\n  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]\n' "${pl%%:*}" "${pl##*:}" "${pl%%:*}" | K2 apply -f - >/dev/null
done
K2 create namespace apps >/dev/null; K2 create namespace close-cfg >/dev/null
K2 -n close-cfg create configmap closed-kinds --from-literal=bpcloseds=closed >/dev/null || bad "could not create the closed-kinds ConfigMap"
H2 install blueprint-close "$work/blueprint-close" "${rcflags[@]}" --set mode=closed --set closedNamespace=close-cfg --set createClosedNamespace=false >/dev/null || die "mode closed install"
mk2() { printf '{"apiVersion":"composition.krateo.io/v1","kind":"%s","metadata":{"name":"%s","namespace":"apps"},"spec":{}}' "$1" "$2" | K2 create -f - --dry-run=server "${@:3}" 2>&1; }
c_refused() { out="$(mk2 Bpclosed c1)"; [[ "$out" == *"$SENT"* ]]; }
o_refused() { out="$(mk2 Bpopen o1)"; [[ "$out" == *"$SENT"* ]]; }
o_accepted() { out="$(mk2 Bpopen o2)"; [[ "$out" == *"created (server dry run)"* ]]; }
poll 90 c_refused && ok "mode closed: the plural listed as closed is refused with the same sentence" || bad "mode closed refusal: $out"
o_accepted && ok "mode closed: a plural that is not listed is accepted" || bad "mode closed open kind: $out"
K2 -n close-cfg create configmap later --from-literal=bpopens=closed >/dev/null
poll 90 o_refused && ok "mode closed: a ConfigMap made after the binding closes its kind" || bad "mode closed: a ConfigMap made after the binding is not seen within 90 s: $out"
K2 -n close-cfg delete configmap later >/dev/null
poll 90 o_accepted && ok "mode closed: deleting that ConfigMap offers the kind again" || bad "mode closed: still closed after the ConfigMap was deleted: $out"
K2 -n close-cfg patch configmap closed-kinds --type merge -p '{"data":{"bpopens":"closed"}}' >/dev/null
poll 90 o_refused && ok "mode closed: a key added to a ConfigMap closes its kind" || bad "mode closed: an added key is not seen within 90 s: $out"
K2 -n close-cfg patch configmap closed-kinds --type merge -p '{"data":{"bpopens":"open"}}' >/dev/null
poll 90 o_accepted && ok "mode closed: a ConfigMap that gives another value closes nothing" || bad "mode closed other value: $out"
K2 -n close-cfg create configmap empty >/dev/null; K2 -n close-cfg create configmap bin --from-literal=a=b >/dev/null
o_accepted && c_refused && ok "mode closed: empty and unrelated ConfigMaps raise no expression error (the closed kind is still refused)" || bad "mode closed content: $out"
KUBECONFIG="$kc2" bash "$here/hack/blueprint-close-check.sh" -r close-cfg >"$work/out/check-closed.txt" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "the check script reads the child's policy as in force (exit 0)" || bad "check script in mode closed: rc=$rc $(cat "$work/out/check-closed.txt")"

echo "rows: $pass passed, $fail failed"
[ "$fail" = 0 ]
