#!/usr/bin/env bash
# Live proof, on a throw-away kind cluster this script creates and deletes (trap), that the Git token's Secret names the server it is for and
# that an existing platform gets it without its control plane restarting.
# Run by .github/workflows/git-provider-token-kind.yaml (or by hand on a machine with kind, helm, kubectl, docker, python3 with PyYAML).
#
# What is real: External Secrets Operator 2.14.0 (the version the platform pins) with its CRDs and controllers; a REAL vcluster 0.37.9 (loft chart)
# installed with the Vcluster CR spec rendered by THIS chart and by the chart at OLD_REF (helm template --dry-run=server, so every lookup reads the
# cluster); the git-provider-token chart's own objects; the ClusterSecretStore that only tenant namespaces may use; the vcluster sync.
# What is a stand-in, said plainly: GitHub (the chart's GithubAccessToken generator is replaced by ESO's `Fake` generator under the same name; the
# value it makes is a made-up string, not a credential), Google Secret Manager (a placeholder Secret stands in for the App key), and the
# composition controller (it hands the Vcluster CR spec to the loft chart as values, which is what `helm upgrade -f` does here). Only
# experimental.deploy (the nested Krateo installer), the control plane's resource requests and the step-up authentication-config
# volume are dropped from the values, to fit a CI node; etcd is deployed as the chart renders it. The ExternalSecret is applied with two Helm ownership annotations added, because the composition's
# ExternalSecret carries them, and External Secrets copies an ExternalSecret's own annotations onto the Secret when its target has no template.
# The token is compared only by hash and never printed.
#
# Steps (each prints a PASS line; any FAIL names the cause and the diagnostics):
#   1  the parent's token Secret carries git.krateo.io/server-host (github.com by default); the chart refuses a differing platform key (live lookup)
#   2  the two Vcluster specs (OLD_REF and this branch) are identical, and the two ExternalSecrets differ only in target.template
#   3  an existing platform: the token reaches krateo-system/git-provider-credentials in the child; its labels and annotations are recorded
#   4  this branch's ExternalSecret and a vcluster upgrade with this branch's values: the host copy and the Secret INSIDE the platform carry the
#      annotation; data is exactly `token`; the labels that arrived before still arrive; the token hash is unchanged on both sides;
#      the vcluster config Secret, the control plane's and etcd's workload generation, pod template and pods (uid, restarts) are identical before and after
#   5  the host changes (platform key and serverHost set to two hosts): the annotation follows on both sides, same control-plane state, same token hash
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# A platform runs on etcd (the control plane is a Deployment beside an etcd StatefulSet) or, when it is an older one, on sqlite (the control plane is a
# StatefulSet). Every step runs for both, each on its own cluster; DATASTORE=etcd or sqlite runs one.
if [ -z "${DATASTORE:-}" ]; then
  rc=0
  for d in etcd sqlite; do echo "=== control plane on $d"; DATASTORE=$d bash "$0" || rc=1; done
  exit "$rc"
fi
case "$DATASTORE" in etcd) want=deployment.apps ;; sqlite) want=statefulset.apps ;; *) echo "FAIL: DATASTORE is etcd or sqlite"; exit 1 ;; esac
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
eso="${ESO_CHART_VERSION:-2.14.0}"
old_ref="${OLD_REF:-29ec1af4c821d40e43a1aaf1b5af366032f0e4c8}"
cluster="gsh-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
ns=tenant-vc; name=vc; cns=krateo-system; hostsecret="$name-git-provider"; childsecret=git-provider-credentials; ann='git\.krateo\.io/server-host'
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; git -C "$root" worktree remove --force "$work/old" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
C() { K -n "$ns" exec probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
failed=0
diag() {
  K -n "$ns" get pods,externalsecrets 2>&1 | head -20
  K -n "$ns" get externalsecret "$hostsecret" -o jsonpath='{.status.conditions}' 2>&1 | cut -c1-400
  K -n external-secrets logs deploy/external-secrets --tail=15 2>&1 | cut -c1-300
  echo "DIAG host labels=$(host_labels) host annotations(keys)=$(host_annotation_keys) child annotation=[$(child_ann)]"
}
die() { failed=1; echo "FAIL: $1"; diag; exit 1; }
on_err() { local rc=$1 ln=$2 cmd=$3; [ "$failed" = 0 ] || return 0; failed=1; echo "FAIL: command failed (rc=$rc) at line $ln: $cmd"; diag; }
trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
pass() { echo "PASS: $1"; }
sha() { sha256sum | cut -d' ' -f1; }
poll() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" && return 0; sleep 2; done; return 1; }
host_hash() { K -n "$ns" get secret "$hostsecret" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null | sha; }
child_hash() { C -n "$cns" get secret "$childsecret" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null | sha; }
host_ann() { K -n "$ns" get secret "$hostsecret" -o jsonpath="{.metadata.annotations.$ann}" 2>/dev/null; }
child_ann() { C -n "$cns" get secret "$childsecret" -o jsonpath="{.metadata.annotations.$ann}" 2>/dev/null; }
host_ann_is() { [ "$(host_ann)" = "$1" ]; }
child_ann_is() { [ "$(child_ann)" = "$1" ]; }
host_labels() { K -n "$ns" get secret "$hostsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["metadata"].get("labels", {}), sort_keys=True))'; }
child_labels() { C -n "$cns" get secret "$childsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["metadata"].get("labels", {}), sort_keys=True))'; }
host_annotation_keys() { K -n "$ns" get secret "$hostsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["metadata"].get("annotations", {}))))'; }
child_annotation_keys() { C -n "$cns" get secret "$childsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["metadata"].get("annotations", {}))))'; }
host_keys() { K -n "$ns" get secret "$hostsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["data"])))'; }
# The control plane and etcd are found by their labels, whatever kind and name their workloads have.
cp_workload() { K -n "$ns" get deploy,sts -l "app=vcluster,release=$name" -o name; }
etcd_workload() { K -n "$ns" get sts -l "app=vcluster-etcd,release=$name" -o name; }
pods_of() { K -n "$ns" get pods -l "app=$1,release=$name" -o jsonpath="$2"; }
untouched() { # what a configuration change would touch: the config Secret, the control plane's workload and pods, and etcd's
  local w e etcd=""; w="$(cp_workload)"; e="$(etcd_workload)"
  [ -z "$e" ] || etcd="etcd-gen=$(K -n "$ns" get "$e" -o jsonpath='{.metadata.generation}') etcd-uid=$(pods_of vcluster-etcd '{.items[*].metadata.uid}') etcd-restarts=$(pods_of vcluster-etcd '{.items[*].status.containerStatuses[*].restartCount}')"
  echo "secret-rv=$(K -n "$ns" get secret "vc-config-$name" -o jsonpath='{.metadata.resourceVersion}') workload=$w gen=$(K -n "$ns" get "$w" -o jsonpath='{.metadata.generation}') tpl-hash=$(K -n "$ns" get "$w" -o jsonpath='{.spec.template.metadata.annotations}' | sha) pod-uid=$(pods_of vcluster '{.items[*].metadata.uid}') restarts=$(pods_of vcluster '{.items[*].status.containerStatuses[*].restartCount}') $etcd"
}

render() { # render <chart dir> <out file>: the Vcluster and the host ExternalSecret, every lookup against the cluster
  local chart=$1 out=$2
  sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$chart/Chart.yaml"
  H template "$name" "$chart" --dry-run=server -n "$ns" -f "$chart/ci/render-values.yaml" --set instanceName="$name" --set datastore="$DATASTORE" -s templates/vcluster.yaml > "$out"
}
extract() { # extract <render> <values out> <ExternalSecret out> <raw Vcluster spec out>
python3 -I - "$1" "$2" "$3" "$4" "$DATASTORE" <<'PY'
import sys, yaml
docs = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x]
vc = [d for d in docs if d.get("kind") == "Vcluster"][0]
es = [d for d in docs if d.get("kind") == "ExternalSecret" and d["metadata"]["name"] == "vc-git-provider"]
assert len(es) == 1, "the render must hold exactly one ExternalSecret vc-git-provider, found %d" % len(es)
es = es[0]
yaml.safe_dump(vc["spec"], open(sys.argv[4], "w"))
spec = yaml.safe_load(yaml.safe_dump(vc["spec"]))
spec.get("experimental", {}).pop("deploy", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
assert cp["backingStore"]["etcd"]["deploy"]["enabled"] is (sys.argv[5] == "etcd"), "the render does not use the datastore " + sys.argv[5]
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
spec.pop("sleep", None)
assert spec["sync"]["fromHost"]["secrets"]["mappings"]["byName"]["/vc-git-provider"] == "krateo-system/git-provider-credentials", "the render does not map the token Secret"
yaml.safe_dump(spec, open(sys.argv[2], "w"))
# the test's own two edits: a short refresh, and the Helm ownership annotations the composition's ExternalSecret carries
es["spec"]["refreshInterval"] = "5s"
es["metadata"].setdefault("annotations", {}).update({"meta.helm.sh/release-name": "vc", "meta.helm.sh/release-namespace": "tenant-vc"})
yaml.safe_dump(es, open(sys.argv[3], "w"))
PY
}
apply_es() { K apply --server-side --force-conflicts --field-manager=composition -f "$1" >/dev/null; }

[ -f "$root/chart/ci/render-values.yaml" ] || die "chart/ci missing"
git -C "$root" worktree add --detach "$work/old" "$old_ref" >/dev/null 2>&1 || die "cannot check out $old_ref (fetch the history: fetch-depth 0)"
echo "old chart: $old_ref; new chart: this branch"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
H repo add external-secrets https://charts.external-secrets.io >/dev/null
H upgrade --install external-secrets external-secrets/external-secrets --version "$eso" -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 6m >/dev/null
for f in "$root"/chart/ci/crds/*.yaml; do [ "$(basename "$f")" = rendered-kinds.yaml ] || K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace gpt >/dev/null
K create namespace "$ns" >/dev/null; K label namespace "$ns" krateo.io/tenant=true >/dev/null
K -n "$cns" patch configmap selfservice-platform --type merge -p '{"data":{"git-provider-token-store":"git-token-store","git-provider-token-secret":"git-token"}}' >/dev/null
echo "STEP 1: the parent's token chain (git-provider-token chart, Fake generator, placeholder App key)"
parent() { # parent <serverHost or empty> <out>: render the chart against the cluster (its lookup reads the platform ConfigMap)
  local extra=(); [ -z "$1" ] || extra=(--set "serverHost=$1")
  rm -rf "$work/gpt"; cp -R "$root/git-provider-token" "$work/gpt"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/gpt/Chart.yaml"
  H template gpt "$work/gpt" --dry-run=server -n gpt \
    --set privateKeyStore.name=gsm-placeholder --set privateKeyStore.remoteKey=placeholder-key \
    --set-string github.appID=1000 --set-string github.installID=2000 \
    --set tokenSecretName=git-token --set tokenStoreName=git-token-store --set tokenRefreshInterval=5s "${extra[@]}" > "$2"
}
parent "" "$work/parent.yaml"
python3 -I - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
out = []
for d in yaml.safe_load_all(open(f"{w}/parent.yaml")):
    if not d:
        continue
    k, n = d["kind"], d["metadata"]["name"]
    if k == "ExternalSecret" and n == "git-token-app-key":
        continue
    if k == "GithubAccessToken":
        d = {"apiVersion": d["apiVersion"], "kind": "Fake", "metadata": d["metadata"], "spec": {"data": {"token": "made-up-token-v1"}}}
    if k == "ExternalSecret" and n == "git-token":
        for src in d["spec"]["dataFrom"]:
            src["sourceRef"]["generatorRef"]["kind"] = "Fake"
    out.append(d)
yaml.safe_dump_all(out, open(f"{w}/parent-applied.yaml", "w"))
PY
K -n gpt create secret generic git-token-app-key --from-literal=privateKey=placeholder-not-a-key >/dev/null
for i in $(seq 1 10); do K apply -f "$work/parent-applied.yaml" >/dev/null 2>&1 && break; [ "$i" = 10 ] && K apply -f "$work/parent-applied.yaml"; sleep 6; done
parent_ann() { K -n gpt get secret git-token -o jsonpath="{.metadata.annotations.$ann}" 2>/dev/null; }
poll 60 bash -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n gpt get secret git-token -o jsonpath='{.data.token}' 2>/dev/null)\" ]" || die "the parent never minted the token Secret"
poll 30 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n gpt get secret git-token -o jsonpath='{.metadata.annotations.git\\.krateo\\.io/server-host}')\" = github.com ]" || die "the parent's token Secret does not carry the annotation: [$(parent_ann)]"
[ "$(K -n gpt get secret git-token -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["data"])))')" = '["token"]' ] || die "the parent's token Secret holds more than the key token"
K -n gpt wait --for=condition=Ready clustersecretstore/git-token-store --timeout=120s >/dev/null 2>&1 || poll 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get clustersecretstore git-token-store -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" || die "the tenant store is not Ready"
pass "STEP 1: the parent's token Secret carries git.krateo.io/server-host=github.com, data is exactly [token]"
# the chart refuses a platform key that differs from serverHost (a real lookup against the cluster)
K -n "$cns" patch configmap selfservice-platform --type merge -p '{"data":{"git-provider-server-host":"other.example.org"}}' >/dev/null
if parent "" "$work/refused.yaml" 2>"$work/refused.err"; then die "the git-provider-token chart rendered although the platform key names another host"; fi
grep -q "serverHost differs from the platform key git-provider-server-host" "$work/refused.err" || die "the refusal does not carry the fixed text: $(head -c 300 "$work/refused.err")"
! grep -q "other.example.org" "$work/refused.err" || die "the refusal repeats the entered value"
K -n "$cns" patch configmap selfservice-platform --type json -p '[{"op":"remove","path":"/data/git-provider-server-host"}]' >/dev/null
pass "STEP 1: with the platform key set to another host the parent chart refuses, with the fixed text and without the value; key removed again"

echo "STEP 2: render the old and the new customer chart against the same cluster"
cp -R "$work/old/chart" "$work/oldchart"; render "$work/oldchart" "$work/old-render.yaml"
cp -R "$root/chart" "$work/newchart"; render "$work/newchart" "$work/new-render.yaml"
extract "$work/old-render.yaml" "$work/old-values.yaml" "$work/old-es.yaml" "$work/old-spec.yaml"
extract "$work/new-render.yaml" "$work/new-values.yaml" "$work/new-es.yaml" "$work/new-spec.yaml"
cmp -s "$work/old-spec.yaml" "$work/new-spec.yaml" || { diff "$work/old-spec.yaml" "$work/new-spec.yaml" | head -20; die "the Vcluster spec differs between the old and the new chart"; }
python3 -I - "$work" <<'PY' || die "the two ExternalSecrets differ in more than target.template"
import sys, yaml, copy
w = sys.argv[1]
o, n = yaml.safe_load(open(f"{w}/old-es.yaml")), yaml.safe_load(open(f"{w}/new-es.yaml"))
assert "template" not in o["spec"]["target"], "control: the old ExternalSecret already has a target template"
assert n["spec"]["target"]["template"]["metadata"]["annotations"] == {"git.krateo.io/server-host": "github.com"}, n["spec"]["target"]["template"]
n2 = copy.deepcopy(n); del n2["spec"]["target"]["template"]
assert o == n2, "the ExternalSecrets differ beyond target.template"
print("labels the template carries:", sorted(n["spec"]["target"]["template"]["metadata"]["labels"]))
assert n["spec"]["target"]["template"]["metadata"]["labels"] == o["metadata"]["labels"], "the template does not repeat the ExternalSecret's labels"
assert n["spec"]["data"] == [{"secretKey": "token", "remoteRef": {"key": "git-token", "property": "token"}}]
PY
pass "STEP 2: the Vcluster spec is byte-identical; the ExternalSecrets differ only in target.template (the annotation, and the labels repeated)"

echo "STEP 3: an existing platform on the OLD chart: vcluster 0.37.9, the old ExternalSecret"
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
H install "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/old-values.yaml" --wait --timeout 5m || die "vcluster did not install"
w="$(cp_workload)"; [ "${w%/*}" = "$want" ] || die "expected one control-plane workload of kind $want by label, found [$w]"
K -n "$ns" rollout status "$w" --timeout=300s >/dev/null || die "the control plane is not ready"
e="$(etcd_workload)"
if [ "$DATASTORE" = etcd ]; then
  [ -n "$e" ] || die "no etcd workload found by label"
  K -n "$ns" rollout status "$e" --timeout=300s >/dev/null || die "etcd is not ready"
else
  [ -z "$e" ] || die "an etcd workload exists on a sqlite platform: [$e]"
fi
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
      command: [sleep, "7200"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod not ready"
for i in $(seq 1 90); do C get ns >/dev/null 2>&1 && break; sleep 3; done
C get ns "$cns" >/dev/null 2>&1 || C create namespace "$cns" >/dev/null
apply_es "$work/old-es.yaml"
poll 90 bash -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n $ns get secret $hostsecret -o name 2>/dev/null)\" ]" || die "the old ExternalSecret made no host Secret"
poll 90 bash -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n $ns exec probe -- kubectl --kubeconfig /kc/config --server https://$name.$ns:443 -n $cns get secret $childsecret -o name 2>/dev/null)\" ]" || die "the token never reached the platform as $childsecret"
H0="$(host_hash)"; C0="$(child_hash)"
[ "$H0" = "$C0" ] && [ -n "$H0" ] || die "host and child token hashes differ before the change"
[ -z "$(host_ann)" ] && [ -z "$(child_ann)" ] || die "control: the old chart already annotates the Secret"
L0="$(host_labels)"; CL0="$(child_labels)"; HA0="$(host_annotation_keys)"; CA0="$(child_annotation_keys)"; U0="$(untouched)"
pass "STEP 3: old chart: token reached the platform (host hash = child hash, not printed); host labels=$L0 annotation keys=$HA0; child labels=$CL0 annotation keys=$CA0"
echo "control-plane state before: $U0"
incomplete() { case "$U0 " in *"gen= "*|*"pod-uid= "*|*"restarts= "*|*"etcd-uid= "*) return 0 ;; esac; [ "$DATASTORE" = sqlite ] || case "$U0" in *etcd-uid=*) ;; *) return 0 ;; esac; return 1; }
! incomplete || die "the control-plane state is incomplete, a comparison would prove nothing: [$U0]"

echo "STEP 4: the update: this branch's ExternalSecret and vcluster values"
apply_es "$work/new-es.yaml"
H upgrade "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/new-values.yaml" --wait --timeout 5m >/dev/null || die "the vcluster upgrade failed"
poll 60 host_ann_is github.com || die "the host Secret never got the annotation: [$(host_ann)]"
poll 90 child_ann_is github.com || die "the Secret inside the platform never got the annotation: [$(child_ann)]"
[ "$(host_keys)" = '["token"]' ] || die "the host Secret's data is not exactly [token]: $(host_keys)"
[ "$(C -n "$cns" get secret "$childsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["data"])))')" = '["token"]' ] || die "the platform's Secret data is not exactly [token]"
H1="$(host_hash)"; C1="$(child_hash)"
[ "$H1" = "$H0" ] && [ "$C1" = "$C0" ] || die "the token changed across the update (hashes differ)"
L1="$(host_labels)"; CL1="$(child_labels)"
python3 -I - "$L0" "$L1" "$CL0" "$CL1" <<'PY' || die "a label that arrived before no longer arrives"
import sys, json
l0, l1, c0, c1 = (json.loads(a) for a in sys.argv[1:])
miss = {k: v for k, v in l0.items() if l1.get(k) != v}
cmiss = {k: v for k, v in c0.items() if c1.get(k) != v}
assert not miss, ("host labels lost or changed", miss)
assert not cmiss, ("child labels lost or changed", cmiss)
PY
HA1="$(host_annotation_keys)"; CA1="$(child_annotation_keys)"
echo "annotation keys on the host copy: before=$HA0 after=$HA1"
echo "annotation keys inside the platform: before=$CA0 after=$CA1"
U1="$(untouched)"; echo "control-plane state after:  $U1"
[ "$U0" = "$U1" ] || die "the control plane changed: before=[$U0] after=[$U1]"
pass "STEP 4: both sides carry git.krateo.io/server-host=github.com; data exactly [token]; every label that arrived before still arrives; token hash unchanged on both sides; config Secret, control-plane and etcd workload generation, pod template, pod uids and restarts identical"

echo "STEP 5: the host changes: platform key and the parent's serverHost name two hosts"
# STEP 3 removed the CI StorageClass so that the disks got a real one. A render of an existing etcd platform checks that the default class is of the
# snapshot class's CSI driver, as on a real cluster: put the class back (the disks keep theirs).
python3 -I - "$root/chart/ci/profile-objects.yaml" <<'PY' | K apply -f - >/dev/null
import sys, yaml
print(yaml.safe_dump_all([d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "StorageClass"]))
PY
K -n "$cns" patch configmap selfservice-platform --type merge -p '{"data":{"git-provider-server-host":"git.example.org,git.example.org:8443"}}' >/dev/null
parent "git.example.org\\,git.example.org:8443" "$work/parent2.yaml" || die "the parent chart refused two matching hosts"
render "$work/newchart" "$work/new2-render.yaml"
extract "$work/new2-render.yaml" "$work/new2-values.yaml" "$work/new2-es.yaml" "$work/new2-spec.yaml"
cmp -s "$work/new-spec.yaml" "$work/new2-spec.yaml" || die "the Vcluster spec changed with the host"
apply_es "$work/new2-es.yaml"
poll 60 host_ann_is "git.example.org,git.example.org:8443" || die "the host Secret did not follow the key: [$(host_ann)]"
poll 90 child_ann_is "git.example.org,git.example.org:8443" || die "the platform's Secret did not follow: [$(child_ann)]"
[ "$(host_hash)" = "$H0" ] && [ "$(child_hash)" = "$C0" ] || die "the token changed when the host changed"
U2="$(untouched)"; [ "$U0" = "$U2" ] || die "the control plane changed when the host changed: before=[$U0] after=[$U2]"
pass "STEP 5: the annotation followed on both sides (two hosts, one with a port), same token hash, same control-plane state"
echo "all git-server-host checks passed ($DATASTORE)"
