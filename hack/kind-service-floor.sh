#!/usr/bin/env bash
# Live proof of the tenant Service floor (tenant-admission/templates/services.yaml): a REAL vcluster 0.37.9 on a throw-away kind cluster,
# installed with the values THIS chart renders, with the tenant-admission policies rendered from this checkout. Run by
# .github/workflows/tenant-admission-services-kind.yaml. The cluster's life is inside this script (create, test, delete by name, trap).
#
# What is real: the apiserver and its ValidatingAdmissionPolicy engine, the vcluster syncer (so the marker label, the syncer's ServiceAccount
# and the child's view of a refusal are what a tenant gets), the policies and bindings. What is stand-in: the edge Gateway's own proxy
# Service is created by the test as a host Service of type LoadBalancer with no marker (the gateway controller is not installed; what the
# policy needs from it is only that it is not the syncer and carries no marker), and kind never gives a LoadBalancer an address.
#
# Steps (each prints PASS or FAIL; the script runs all of them and exits 1 if any failed):
#   A  the syncer's identity: the control-plane pod's ServiceAccount is <prefix><name>, and a synced Service carries the marker, whose
#      value a tenant cannot change from the child (a forged label on a child Service is overwritten on the host)
#   B  with ingress-domain in the platform ConfigMap, the SYNCER cannot create a LoadBalancer, a marked Service by anybody cannot,
#      the edge's own LoadBalancer (no marker, not the syncer) can, a ClusterIP can, an unlabelled namespace is untouched
#   C  spec.externalIPs is refused for every Service of a tenant namespace: the syncer, a marked Service, and a Service with no marker
#      created by another identity
#   D  updates and deletion: Services that existed before the policies keep working; only a new violation is refused
#   E  what the person in the child sees after a refusal: the child's own create or patch fails with the policy message (CHILD VIEW lines)
#   E3 the way out: taking the change back in the child brings the Service into sync again
#   F  without ingress-domain (absent key, empty value, missing ConfigMap) a LoadBalancer is admitted through the real syncer, and
#      externalIPs is still refused; with the key back, the refusal is back
#   G  NodePort through the real syncer (recorded as INFO: no rule covers it)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="service-floor-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
ns=tenant-vc; name=vc
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K -n "$ns" get pods,pvc -o wide 2>&1 | head -20; K -n "$ns" describe pod "$name-0" 2>&1 | tail -30; K -n "$ns" get events 2>&1 | tail -15; echo "values used:"; head -c 3000 "$work/values.yaml" 2>/dev/null; K -n "$ns" logs "statefulset/$name" --tail=60 2>&1 | tail -60 || true; exit 1; }
pass() { echo "PASS: $1"; }
# the child, through the probe pod
C() { K -n "$ns" exec probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
poll() { local t=$1 want=$2 fn=$3 i; for i in $(seq 1 "$t"); do [ "$($fn)" = "$want" ] && return 0; sleep 2; done; return 1; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null

echo "STEP 1: render the child vcluster values from this chart"
cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
H template "$name" "$work/chart" --dry-run=server -n "$ns" -f "$root/chart/ci/render-values.yaml" --set instanceName="$name" -s templates/vcluster.yaml > "$work/vc-cr.yaml"
python3 -I - "$work/vc-cr.yaml" "$work/values.yaml" <<'PY'
import sys, yaml, json
d = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x.get("kind") == "Vcluster"][0]
spec = d["spec"]
spec.get("experimental", {}).pop("deploy", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
cp.setdefault("backingStore", {}).setdefault("etcd", {}).setdefault("deploy", {})["enabled"] = False
# the child apiserver's step-up authentication-config (a host ConfigMap this test does not create) is not under test
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
for k in ("sleep",): spec.pop(k, None)
yaml.safe_dump(spec, open(sys.argv[2], "w"))
print("sync:", json.dumps(spec.get("sync", {}), sort_keys=True))
PY
pass "STEP 1: the vcluster values were rendered by this chart"

echo "STEP 2: install vcluster 0.37.9 with those values"
# chart/ci declares a stand-in default StorageClass (no provisioner behind it) for the render gate (used above); kind's own `standard` provisions volumes.
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
H install "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/values.yaml" --wait --timeout 4m \
  || die "vcluster did not install"
K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "vcluster pod not ready"
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
      command: [sleep, "3600"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod not ready"
for i in $(seq 1 60); do C get ns >/dev/null 2>&1 && break; sleep 3; done
C get ns >/dev/null 2>&1 || die "the child API did not answer"
C get ns krateo-system >/dev/null 2>&1 || C create namespace krateo-system >/dev/null
pass "STEP 2: vcluster 0.37.9 is up, the child answers, krateo-system exists in the child"

# ---- from here on: the policies and the tests -------------------------------------------------------------------------------------
fail=0
ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
info() { echo "INFO: $1"; }
MSG_LB="a Service of type LoadBalancer is not allowed in this tenant"
MSG_EI="spec.externalIPs is not allowed"
plain_ns="plain-ns"
hn() { echo "$1-x-default-x-$name"; }
host_has() { K -n "$ns" get svc "$(hn "$1")" >/dev/null 2>&1; }
host_field() { K -n "$ns" get svc "$(hn "$1")" -o "jsonpath=$2" 2>/dev/null; }
wait_host() { local _; for _ in $(seq 1 "${2:-60}"); do host_has "$1" && return 0; sleep 2; done; return 1; }
# the syncer's own identity, from the control-plane pod
sa="$(K -n "$ns" get pod "$name-0" -o jsonpath='{.spec.serviceAccountName}')"
AS() { K --as="system:serviceaccount:$ns:$sa" "$@"; }
svc() { # name type labels-json-body extra-spec-line
cat <<Y
apiVersion: v1
kind: Service
metadata: {name: $1, labels: {${3:-}}}
spec:
  type: $2
  ports: [{port: 80}]
${4:-}
Y
}
MARK="\"vcluster.loft.sh/managed-by\": \"$name\""

echo "STEP A: the syncer's identity and the marker"
case "$sa" in vc-*) ok "A1: the control-plane pod runs as ServiceAccount '$sa', which starts with the policies' default prefix 'vc-'";; *) bad "A1: ServiceAccount '$sa' does not start with vc-: set syncerServiceAccountPrefix";; esac
C -n default create service clusterip cip --tcp=80:80 >/dev/null || die "could not create the child Service cip"
C -n default create service clusterip tamper --tcp=80:80 >/dev/null
C -n default label svc tamper vcluster.loft.sh/managed-by=forged --overwrite >/dev/null || die "could not label the child Service tamper"
wait_host cip 90 || die "the ClusterIP Service did not sync to the host"
wait_host tamper 90 || die "the tampered Service did not sync to the host"
m="$(host_field cip '{.metadata.labels.vcluster\.loft\.sh/managed-by}')"
[ "$m" = "$name" ] && ok "A2: a synced Service carries the marker vcluster.loft.sh/managed-by=$m" || bad "A2: the synced Service's marker is '$m', expected '$name'"
t="$(host_field tamper '{.metadata.labels.vcluster\.loft\.sh/managed-by}')"
[ "$t" = "$name" ] && ok "A3: a child label vcluster.loft.sh/managed-by=forged did not reach the host: the marker is '$t'" || bad "A3: the host marker of the tampered Service is '$t', the child's label won"
C -n default label svc cip vcluster.loft.sh/managed-by- >/dev/null 2>&1 || true
sleep 6
m2="$(host_field cip '{.metadata.labels.vcluster\.loft\.sh/managed-by}')"
[ "$m2" = "$name" ] && ok "A4: removing the label in the child leaves the host marker in place" || bad "A4: the host marker after the child removed its label is '$m2'"

echo "STEP 3: Services that exist before the policies (a LoadBalancer, an externalIPs list of two) and the platform ConfigMap as it is"
K -n "$ns" create -f - >/dev/null <<Y
$(svc legacy-lb LoadBalancer "$MARK")
---
$(svc legacy-ei ClusterIP "$MARK" "  externalIPs: [192.0.2.10, 192.0.2.11]")
---
$(svc up ClusterIP "$MARK")
Y
K get cm -n krateo-system selfservice-platform -o jsonpath='{.data.ingress-domain}' | grep -q . || die "the platform ConfigMap has no ingress-domain: chart/ci/profile-objects.yaml changed"
K create namespace "$plain_ns" >/dev/null

echo "STEP 4: install the policies from this checkout, label the tenant namespace"
cp -R "$root/tenant-admission" "$work/ta"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/ta/Chart.yaml"
H template ta "$work/ta" | K apply -f - >/dev/null || die "the policies did not apply"
K label namespace "$ns" krateo.io/tenant=true >/dev/null
refused_lb() { local o; o="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc "$1" LoadBalancer "")" || true)"; grep -qF "$MSG_LB" <<<"$o"; }
for _ in $(seq 1 60); do refused_lb probe && break; sleep 2; done
if ! refused_lb probe; then
  echo "DIAG: syncer-identity dry run: $(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc probe LoadBalancer "")" | head -c 600)"
  echo "DIAG: admin dry run with the marker: $(K -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc probe LoadBalancer "$MARK")" | head -c 600)"
  echo "DIAG: syncer-identity ClusterIP: $(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc probe2 ClusterIP "")" | head -c 400)"
  echo "DIAG: edge-like LoadBalancer (no marker, admin): $(K -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc probe3 LoadBalancer "")" | head -c 400)"
  echo "DIAG: a refusal that does not carry the policy message is the policy failing closed (an expression error), not a refusal of the Service"
  echo "DIAG: policies:"; K get validatingadmissionpolicy,validatingadmissionpolicybinding 2>&1 | head -20
  K get validatingadmissionpolicy krateo-tenant-no-loadbalancer -o jsonpath='{.status}' 2>&1 | head -c 1500; echo
  K get ns "$ns" --show-labels 2>&1 | head -3
  die "the LoadBalancer policy never took effect"
fi
ok "STEP 4: the policies are in force"

echo "STEP B: LoadBalancer, with ingress-domain in the platform ConfigMap"
out="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc b1 LoadBalancer "")" || true)"
grep -qF "$MSG_LB" <<<"$out" && ok "B1: the syncer's ServiceAccount cannot create a LoadBalancer: ${out:0:230}" || bad "B1: $out"
out="$(K -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc b2 LoadBalancer "$MARK")" || true)"
grep -qF "$MSG_LB" <<<"$out" && ok "B2: an admin cannot create a LoadBalancer that carries the marker either" || bad "B2: $out"
out="$(K -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc b3 LoadBalancer "\"gateway.networking.k8s.io/gateway-name\": \"edge\"")" || true)"
grep -q "created" <<<"$out" && ! grep -qF "$MSG_LB" <<<"$out" && ok "B3: the edge's own LoadBalancer (no marker, not the syncer) is admitted" || bad "B3: $out"
out="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc b4 ClusterIP "")" || true)"
grep -q "created" <<<"$out" && ok "B4: the syncer can create a ClusterIP Service" || bad "B4: $out"
out="$(K -n "$plain_ns" create --dry-run=server -f - 2>&1 <<<"$(svc b5 LoadBalancer "$MARK")" || true)"
grep -q "created" <<<"$out" && ok "B5: the same LoadBalancer is admitted in a namespace without the tenant label" || bad "B5: $out"

echo "STEP C: spec.externalIPs"
out="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc c1 ClusterIP "" "  externalIPs: [192.0.2.50]")" || true)"
grep -qF "$MSG_EI" <<<"$out" && ok "C1: the syncer cannot create a Service with externalIPs: ${out:0:230}" || bad "C1: $out"
out="$(K -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc c2 ClusterIP "$MARK" "  externalIPs: [192.0.2.50]")" || true)"
grep -qF "$MSG_EI" <<<"$out" && ok "C2: a marked Service with externalIPs is refused for an admin" || bad "C2: $out"
out="$(K -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc c4 ClusterIP "" "  externalIPs: [192.0.2.50]")" || true)"
grep -qF "$MSG_EI" <<<"$out" && ok "C4: a Service with no marker, created by another identity (an admin), with externalIPs is refused too" || bad "C4: $out"
out="$(K -n "$plain_ns" create --dry-run=server -f - 2>&1 <<<"$(svc c3 ClusterIP "$MARK" "  externalIPs: [192.0.2.50]")" || true)"
grep -q "created" <<<"$out" && ok "C3: externalIPs is admitted in a namespace without the tenant label" || bad "C3: $out"

echo "STEP D: updates and deletion of what existed before"
out="$(AS -n "$ns" patch svc legacy-lb --type merge -p '{"metadata":{"labels":{"touched":"1"}}}' 2>&1 || true)"
grep -q "patched" <<<"$out" && ok "D1: an existing LoadBalancer can be updated" || bad "D1: $out"
out="$(AS -n "$ns" patch svc legacy-ei --type merge -p '{"metadata":{"labels":{"touched":"1"}}}' 2>&1 || true)"
grep -q "patched" <<<"$out" && ok "D2: a Service with externalIPs can be updated with the list unchanged" || bad "D2: $out"
out="$(AS -n "$ns" patch svc legacy-ei --type merge -p '{"spec":{"externalIPs":["192.0.2.10"]}}' 2>&1 || true)"
grep -q "patched" <<<"$out" && ok "D3: the externalIPs list can shrink" || bad "D3: $out"
out="$(AS -n "$ns" patch svc legacy-ei --type merge -p '{"spec":{"externalIPs":["192.0.2.10","192.0.2.77"]}}' 2>&1 || true)"
grep -qF "$MSG_EI" <<<"$out" && ok "D4: a new address in the list is refused" || bad "D4: $out"
out="$(AS -n "$ns" patch svc up --type merge -p '{"spec":{"type":"LoadBalancer"}}' 2>&1 || true)"
grep -qF "$MSG_LB" <<<"$out" && ok "D5: turning an existing ClusterIP Service into a LoadBalancer is refused" || bad "D5: $out"
out="$(AS -n "$ns" delete svc legacy-lb 2>&1 || true)"
grep -q "deleted" <<<"$out" && ok "D6: the existing LoadBalancer can be deleted" || bad "D6: $out"

echo "STEP E: the real syncer, what the person in the child sees"
# vcluster writes the host Service while the child's request is being served, so a refusal on the host is an error of the child's own request.
out="$(C -n default create service loadbalancer lb --tcp=80:80 2>&1 || true)"
echo "CHILD VIEW: kubectl create service loadbalancer lb, in the child:"; sed 's/^/CHILD VIEW:   /' <<<"$out"
grep -qF "$MSG_LB" <<<"$out" && ok "E1: the child's create of a LoadBalancer fails and the error carries the policy's message" || bad "E1: the child's create did not fail with the policy message"
C -n default get svc lb >/dev/null 2>&1 && bad "E2: the Service lb exists in the child although the host refused it" || ok "E2: no Service lb exists in the child"
host_has lb && bad "E3: the LoadBalancer reached the host" || ok "E3: the child's LoadBalancer did not reach the host"
C -n default create service clusterip ei --tcp=80:80 >/dev/null || bad "E4: could not create the ClusterIP Service ei in the child"
out="$(C -n default patch svc ei --type merge -p '{"spec":{"externalIPs":["192.0.2.60"]}}' 2>&1 || true)"
echo "CHILD VIEW: kubectl patch svc ei (externalIPs), in the child:"; sed 's/^/CHILD VIEW:   /' <<<"$out"
if grep -qF "$MSG_EI" <<<"$out"; then ok "E5: the child's patch that adds externalIPs fails with the policy's message"
else info "E5: an UPDATE is not refused in the child: the child's apiserver accepts the patch and the host refuses the syncer's later write (see the next lines)"; fi
[ -z "$(host_field ei '{.spec.externalIPs}')" ] && ok "E6: the host copy of ei has no externalIPs" || bad "E6: the host copy of ei has externalIPs: $(host_field ei '{.spec.externalIPs}')"
out="$(K -n "$ns" exec -i probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" -n default create -f - 2>&1 <<<"$(svc ei2 ClusterIP "" "  externalIPs: [192.0.2.61]")" || true)"
echo "CHILD VIEW: kubectl create -f (a ClusterIP Service with externalIPs), in the child:"; sed 's/^/CHILD VIEW:   /' <<<"$out"
grep -qF "$MSG_EI" <<<"$out" && ok "E7: the child's create of a Service with externalIPs fails and the error carries the policy's message" || bad "E7: the child's create with externalIPs did not fail with the policy message"
host_has ei2 && bad "E8: the Service with externalIPs reached the host" || ok "E8: the Service with externalIPs did not reach the host"
echo "CHILD VIEW: externalIPs of ei in the child after the refused patch: '$(C -n default get svc ei -o jsonpath='{.spec.externalIPs}' 2>&1)'"


echo "STEP E2: later changes of an existing Service: the child accepts them, what does the host do"
watch_absent() { local t=$1 i; shift; for ((i = 0; i < t; i += 5)); do if "$@"; then return 1; fi; sleep 5; done; return 0; }
ei_on_host() { [ -n "$(host_field ei '{.spec.externalIPs}')" ]; }
cip_lb_on_host() { [ "$(host_field cip '{.spec.type}')" = "LoadBalancer" ]; }
logs_about() { K -n "$ns" logs "statefulset/$name" --tail=800 2>&1 | grep -E "default/$1\b|$1-x-default" | tail -6 | cut -c1-420 | sed 's/^/CHILD VIEW:   /'; }
watch_absent 45 ei_on_host && ok "E9: over 45 s the host copy of ei never got the externalIPs the child holds" || bad "E9: the host copy of ei got externalIPs"
echo "CHILD VIEW: ei, events:"; C -n default describe svc ei 2>&1 | sed -n '/^Events/,$p' | sed 's/^/CHILD VIEW:   /'
echo "CHILD VIEW: ei, status: $(C -n default get svc ei -o jsonpath='{.status}' 2>&1)"
echo "CHILD VIEW: ei, the syncer's log lines:"; logs_about ei
C -n default patch svc ei --type json -p '[{"op":"replace","path":"/spec/ports/0/port","value":82}]' >/dev/null 2>&1 || true
C -n default create service clusterip other --tcp=80:80 >/dev/null || bad "E10: could not create the Service other"
wait_host other 60 && ok "E10: another Service created after the refused update still reaches the host" || bad "E10: another Service did not reach the host after a refused update"
C -n default patch svc other --type json -p '[{"op":"replace","path":"/spec/ports/0/port","value":81}]' >/dev/null 2>&1 || true
for _ in $(seq 1 20); do [ "$(host_field other '{.spec.ports[0].port}')" = "81" ] && break; sleep 2; done
[ "$(host_field other '{.spec.ports[0].port}')" = "81" ] && ok "E11: a change of another Service still reaches the host after a refused update" || bad "E11: a change of another Service did not reach the host (port $(host_field other '{.spec.ports[0].port}'))"
sleep 10
info "E12: a harmless change (port 80 to 82) on the Service whose update the host refused: host port is now $(host_field ei '{.spec.ports[0].port}') (82 means harmless changes still sync, 80 means that Service is stuck)"
out="$(C -n default patch svc cip --type merge -p '{"spec":{"type":"LoadBalancer"}}' 2>&1 || true)"
echo "CHILD VIEW: kubectl patch svc cip (ClusterIP to LoadBalancer), in the child:"; sed 's/^/CHILD VIEW:   /' <<<"$out"
watch_absent 40 cip_lb_on_host && ok "E13: over 40 s the host copy of cip never became a LoadBalancer (host type $(host_field cip '{.spec.type}'), the child shows $(C -n default get svc cip -o jsonpath='{.spec.type}' 2>&1))" || bad "E13: the host copy of cip became a LoadBalancer"
echo "CHILD VIEW: cip, events:"; C -n default describe svc cip 2>&1 | sed -n '/^Events/,$p' | sed 's/^/CHILD VIEW:   /'
echo "CHILD VIEW: cip, the syncer's log lines:"; logs_about cip

echo "STEP E3: the way out: take the change back"
C -n default patch svc ei --type merge -p '{"spec":{"externalIPs":null}}' >/dev/null 2>&1 || bad "E14: could not remove externalIPs from ei in the child"
for _ in $(seq 1 30); do [ "$(host_field ei '{.spec.ports[0].port}')" = "82" ] && break; sleep 2; done
[ "$(host_field ei '{.spec.ports[0].port}')" = "82" ] && ok "E14: after externalIPs is removed in the child, the port change reaches the host (port 82)" || bad "E14: ei is still stuck after externalIPs was removed (host port $(host_field ei '{.spec.ports[0].port}'))"
C -n default patch svc cip --type merge -p '{"spec":{"type":"ClusterIP"}}' >/dev/null 2>&1 || bad "E15: could not put cip back to ClusterIP in the child"
C -n default patch svc cip --type json -p '[{"op":"replace","path":"/spec/ports/0/port","value":83}]' >/dev/null 2>&1 || true
for _ in $(seq 1 30); do [ "$(host_field cip '{.spec.ports[0].port}')" = "83" ] && break; sleep 2; done
[ "$(host_field cip '{.spec.ports[0].port}')" = "83" ] && ok "E15: after cip is back to ClusterIP in the child, a port change reaches the host (port 83)" || bad "E15: cip is still stuck after it went back to ClusterIP (host port $(host_field cip '{.spec.ports[0].port}'), type $(host_field cip '{.spec.type}'))"

echo "STEP F: no edge"
dom="$(K -n krateo-system get cm selfservice-platform -o jsonpath='{.data.ingress-domain}')"
K -n krateo-system patch cm selfservice-platform --type json -p '[{"op":"remove","path":"/data/ingress-domain"}]' >/dev/null
adm_lb() { local o; o="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc "$1" LoadBalancer "")" || true)"; grep -q "created" <<<"$o"; }
for _ in $(seq 1 60); do adm_lb f0 && break; sleep 2; done
adm_lb f0 && ok "F1: key absent: the syncer can create a LoadBalancer" || bad "F1: still refused with the key absent"
out="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc f1 ClusterIP "" "  externalIPs: [192.0.2.50]")" || true)"
grep -qF "$MSG_EI" <<<"$out" && ok "F2: key absent: externalIPs is still refused" || bad "F2: $out"
C -n default create service loadbalancer lb2 --tcp=80:80 >/dev/null
if wait_host lb2 90; then
  [ "$(host_field lb2 '{.spec.type}')" = "LoadBalancer" ] && ok "F3: through the real syncer, a child's LoadBalancer reaches the host as a LoadBalancer (same cluster, edge off): the refusal in step E was this policy" || bad "F3: lb2 on the host has type $(host_field lb2 '{.spec.type}')"
else bad "F3: lb2 never reached the host with the edge off"; fi
K -n krateo-system patch cm selfservice-platform --type merge -p '{"data":{"ingress-domain":""}}' >/dev/null
for _ in $(seq 1 60); do adm_lb f2 && break; sleep 2; done
adm_lb f2 && ok "F4: key present but empty: a LoadBalancer is admitted" || bad "F4: refused with an empty key"
K -n krateo-system get cm selfservice-platform -o json > "$work/platform-cm.json"
K -n krateo-system delete cm selfservice-platform >/dev/null
for _ in $(seq 1 60); do adm_lb f3 && break; sleep 2; done
adm_lb f3 && ok "F5: ConfigMap missing: a LoadBalancer is admitted" || bad "F5: refused with the ConfigMap missing"
out="$(AS -n "$ns" create --dry-run=server -f - 2>&1 <<<"$(svc f4 ClusterIP "" "  externalIPs: [192.0.2.50]")" || true)"
grep -qF "$MSG_EI" <<<"$out" && ok "F6: ConfigMap missing: externalIPs is still refused" || bad "F6: $out"
python3 -I - "$work/platform-cm.json" "$dom" > "$work/platform-cm-restore.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["data"]["ingress-domain"] = sys.argv[2]
for k in ("resourceVersion", "uid", "creationTimestamp", "managedFields"): d["metadata"].pop(k, None)
print(json.dumps(d))
PY
K create -f "$work/platform-cm-restore.json" >/dev/null
for _ in $(seq 1 60); do refused_lb f5 && break; sleep 2; done
refused_lb f5 && ok "F7: ConfigMap and key back: the refusal is back" || bad "F7: still admitted after the key came back"
host_has lb2 && [ "$(AS -n "$ns" patch svc "$(hn lb2)" --type merge -p '{"metadata":{"labels":{"touched":"1"}}}' 2>&1 | grep -c patched)" = "1" ] \
  && ok "F8: the LoadBalancer that reached the host while the edge was off keeps working with the edge back: it can be updated" || bad "F8: lb2 could not be updated after the edge came back"

echo "STEP G: NodePort through the real syncer (recorded only)"
C -n default create service nodeport np --tcp=80:80 >/dev/null
if wait_host np 90; then info "G1: a child's NodePort Service reaches the host: type $(host_field np '{.spec.type}'), nodePort $(host_field np '{.spec.ports[0].nodePort}'); no policy covers it"; else info "G1: the NodePort Service did not reach the host"; fi

[ "$fail" = "0" ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
