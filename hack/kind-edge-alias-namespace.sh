#!/usr/bin/env bash
# Live proof that the tenant edge's alias Services select only the pods of the platform's own namespace in the child
# (chart/templates/ingress.yaml). A REAL vcluster 0.37.9 on a throw-away kind cluster, installed with the values THIS chart renders; the
# alias Services are rendered by the chart too. Run by .github/workflows/edge-alias-namespace-kind.yaml. The cluster's life is inside
# this script (create, test, delete by name, trap).
#
# What is real: the vcluster syncer (so the labels a host pod gets, and what a tenant's own label of the same name becomes, are what a
# tenant gets), the control plane, the Services, the EndpointSlice controller. What is a stand-in: there is no edge Gateway on kind, so
# "the route answers" is the alias Service answering a request from a pod in the host namespace (the edge's route forwards to that Service).
#
# Steps (each prints PASS or FAIL; the script runs all of them and exits 1 on any FAIL or if fewer assertions ran than planned):
#   1  render the child's vcluster values and the alias Services from this chart; the same Services as the previous release shipped them
#      (ingress.yaml of the base commit, before the namespace selector) for the positive control
#   2  install vcluster, make the child
#   3  for every alias Service, a real pod in the platform's namespace and a stray pod in another namespace, both with the Service's labels
#   4  premise: the syncer writes the namespace label on the host pod and a tenant's own label of that name does not win
#   5  positive control: with the PREVIOUS Services, the stray pod of every Service is one of its endpoints
#   6  the update in place: the control plane's pod and its StatefulSet are untouched
#   7  with THIS chart's Services, no stray pod is an endpoint, every real pod still is, and the authn Service answers from the real pod only
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
base_commit="${BASE_COMMIT:-c4d74af}"
# The test pods' web server: busybox with its httpd, which stays open between requests (no gap between two answers), pinned by digest.
web="mirror.gcr.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
img="mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887"
cluster="edge-alias-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
ns=tenant-vc; name=vc
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K -n "$ns" get pods,svc -o wide 2>&1 | head -60; K -n "$ns" get endpointslices 2>&1 | head -40; K -n "$ns" get events 2>&1 | tail -15; exit 1; }
C() { K -n "$ns" exec probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
fail=0; passes=0
ok()  { echo "PASS: $1"; passes=$((passes+1)); }
bad() { echo "FAIL: $1"; fail=1; }

git -C "$root" cat-file -e "$base_commit:chart/templates/ingress.yaml" 2>/dev/null || die "base commit $base_commit is not in this checkout (fetch the history)"
docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null

echo "STEP 1: render the child's values and the alias Services from this chart, and from the base commit"
cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
cp -R "$work/chart" "$work/chart-old"
git -C "$root" show "$base_commit:chart/templates/ingress.yaml" > "$work/chart-old/templates/ingress.yaml"
H template "$name" "$work/chart" --dry-run=server -n "$ns" -f "$root/chart/ci/render-values.yaml" --set instanceName="$name" -s templates/vcluster.yaml > "$work/vc-cr.yaml"
for v in new old; do
  d="$work/chart"; [ "$v" = old ] && d="$work/chart-old"
  H template "$name" "$d" --dry-run=server -n "$ns" -f "$root/chart/ci/render-values.yaml" --set instanceName="$name" -s templates/ingress.yaml > "$work/ingress-$v.yaml"
done
python3 -I - "$work" <<'PY'
import sys, yaml, json
w = sys.argv[1]
d = [x for x in yaml.safe_load_all(open(f"{w}/vc-cr.yaml")) if x and x.get("kind") == "Vcluster"][0]
spec = d["spec"]
spec.get("experimental", {}).pop("deploy", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
cp.setdefault("backingStore", {}).setdefault("etcd", {}).setdefault("deploy", {})["enabled"] = False
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
spec.pop("sleep", None)
yaml.safe_dump(spec, open(f"{w}/values.yaml", "w"))
for v in ("new", "old"):
    svcs = [x for x in yaml.safe_load_all(open(f"{w}/ingress-{v}.yaml")) if x and x.get("kind") == "Service"]
    assert len(svcs) >= 4, f"{v}: only {len(svcs)} alias Services rendered"
    for s in svcs:
        for k in ("resourceVersion", "uid"):
            s["metadata"].pop(k, None)
    yaml.safe_dump_all(svcs, open(f"{w}/svc-{v}.yaml", "w"))
    if v == "new":
        # one line per Service: name, namespace selector value, the selector labels without the syncer's two
        with open(f"{w}/plan.tsv", "w") as f:
            for s in svcs:
                sel = s["spec"]["selector"]
                lab = {k: x for k, x in sel.items() if not k.startswith("vcluster.loft.sh/")}
                f.write("\t".join([s["metadata"]["name"], sel.get("vcluster.loft.sh/namespace", ""), sel["vcluster.loft.sh/managed-by"], json.dumps(lab)]) + "\n")
    else:
        for s in svcs:
            assert "vcluster.loft.sh/namespace" not in s["spec"]["selector"], "the base commit already selects the namespace"
PY
[ "$(wc -l < "$work/plan.tsv")" -ge 4 ] || die "fewer than four alias Services rendered"
svc_count="$(wc -l < "$work/plan.tsv" | tr -d ' ')"
grep -q -- '-voice	' "$work/plan.tsv" && echo "INFO: the voice UI Service is among the rendered Services" || echo "INFO: the voice UI Service is not rendered by the CI values (voiceUi is a platform profile setting, off in chart/ci); it is covered by the unit test of the selector, not by this job"
ok "STEP 1: $svc_count alias Services rendered by this chart, and by the base commit without the namespace selector"
pn="$(cut -f2 "$work/plan.tsv" | sort -u)"
[ "$pn" = "krateo-system" ] && ok "STEP 1b: every alias Service selects the namespace krateo-system" || bad "STEP 1b: the namespace selectors are: $pn"

echo "STEP 2: install vcluster 0.37.9 with the rendered values"
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
H install "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/values.yaml" --wait --timeout 4m || die "vcluster did not install"
K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "vcluster pod not ready"
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: $img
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
C get ns other >/dev/null 2>&1 || C create namespace other >/dev/null
ok "STEP 2: the child answers; krateo-system and other exist in it"

echo "STEP 3: a real pod (platform namespace) and a stray pod (another namespace) for every alias Service, both with its labels"
# One List for the child: per Service a real pod in krateo-system and a stray pod in other, plus one pod whose own namespace label is forged.
python3 -I - "$work" "$web" <<'PY'
import sys, json
w, img = sys.argv[1], sys.argv[2]
def pod(n, ns, lab):
    return {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": n, "namespace": ns, "labels": lab},
            "spec": {"containers": [{"name": "w", "image": img,
                     "command": ["sh", "-c", f"mkdir -p /www && echo {n} > /www/index.html && exec httpd -f -p 8080 -h /www"],
                     "ports": [{"name": "http", "containerPort": 8080}],
                     "readinessProbe": {"httpGet": {"path": "/", "port": 8080}, "periodSeconds": 1}}]}}
items = []
rows = [l.rstrip("\n").split("\t") for l in open(f"{w}/plan.tsv")]
for i, r in enumerate(rows, 1):
    lab = json.loads(r[3])
    items.append(pod(f"real-{i}", "krateo-system", lab))
    items.append(pod(f"stray-{i}", "other", lab))
items.append(pod("forged", "other", dict(json.loads(rows[0][3]), **{"vcluster.loft.sh/namespace": "krateo-system"})))
json.dump({"apiVersion": "v1", "kind": "List", "items": items}, open(f"{w}/pods.json", "w"))
PY
K -n "$ns" exec -i probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" apply -f - < "$work/pods.json" >/dev/null || die "the pods were not accepted by the child"
hn() { echo "$1-x-$2-x-$name"; }
for _ in $(seq 1 120); do
  n="$(K -n "$ns" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.status.phase}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -E '^(real|stray|forged)-' | grep -c '=Runningtrue' || true)"
  [ "$n" = "$((svc_count * 2 + 1))" ] && break; sleep 3
done
[ "$n" = "$((svc_count * 2 + 1))" ] && ok "STEP 3: all $n host pods run" || { K -n "$ns" logs "$(hn real-1 krateo-system)" 2>&1 | tail -5; die "only $n of $((svc_count * 2 + 1)) host pods run"; }

echo "STEP 4: the premise, on the pinned vcluster"
hl() { K -n "$ns" get pod "$1" -o "jsonpath=$2" 2>/dev/null; }
v="$(hl "$(hn real-1 krateo-system)" '{.metadata.labels.vcluster\.loft\.sh/namespace}')"
[ "$v" = "krateo-system" ] && ok "4a: the host pod of the real pod carries vcluster.loft.sh/namespace=$v" || bad "4a: the real pod's namespace label is '$v'"
v="$(hl "$(hn stray-1 other)" '{.metadata.labels.vcluster\.loft\.sh/namespace}')"
[ "$v" = "other" ] && ok "4b: the host pod of the stray pod carries vcluster.loft.sh/namespace=$v" || bad "4b: the stray pod's namespace label is '$v'"
v="$(hl "$(hn forged other)" '{.metadata.labels.vcluster\.loft\.sh/namespace}')"
[ "$v" = "other" ] && ok "4c: a tenant's own label vcluster.loft.sh/namespace=krateo-system on a pod of the other namespace did not reach the host: the label is '$v'" || bad "4c: the forged label won: '$v'"

eps() { K -n "$ns" get endpointslices -l "kubernetes.io/service-name=$1" -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.targetRef.name}{"\n"}{end}' 2>/dev/null | sort -u; }
wait_eps() { # service want-pods-sorted-space-separated ; waits for the exact set
  local _ got; for _ in $(seq 1 60); do got="$(eps "$1" | tr '\n' ' ' | sed 's/ $//')"; [ "$got" = "$2" ] && return 0; sleep 2; done; return 1; }
check_all() { # mode: both | real
  local j=0 sname sns mb lab want got
  while IFS=$'\t' read -r sname sns mb lab; do
    j=$((j+1))
    r="$(hn "real-$j" krateo-system)"; s="$(hn "stray-$j" other)"
    if [ "$1" = both ]; then want="$(printf '%s\n%s\n' "$r" "$s" | sort | tr '\n' ' ' | sed 's/ $//')"; else want="$r"; fi
    if [ "$j" = 1 ]; then f="$(hn forged other)"; [ "$1" = both ] && want="$(printf '%s\n%s\n%s\n' "$r" "$s" "$f" | sort | tr '\n' ' ' | sed 's/ $//')"; fi
    if wait_eps "$sname" "$want"; then
      if [ "$1" = both ]; then ok "$2$sname: the endpoints are the real pod and the stray pod$([ "$j" = 1 ] && echo ' and the pod with the forged label')"; else ok "$3$sname: the only endpoint is the real pod"; fi
    else got="$(eps "$sname" | tr '\n' ' ')"; bad "$2$sname ($1): endpoints are [$got], expected [$want]"; fi
  done < "$work/plan.tsv"
}

echo "STEP 5: positive control, the Services of the base commit"
K -n "$ns" apply -f "$work/svc-old.yaml" >/dev/null || die "the base commit's Services were not applied"
cp_uid="$(K -n "$ns" get pod "$name-0" -o jsonpath='{.metadata.uid}')"; cp_rc="$(K -n "$ns" get pod "$name-0" -o jsonpath='{.status.containerStatuses[*].restartCount}')"
sts_before="$(K -n "$ns" get statefulset "$name" -o json | python3 -I -c 'import sys,json; d=json.load(sys.stdin); print(json.dumps([d["metadata"]["generation"], d["status"].get("updateRevision"), d["spec"]["template"]], sort_keys=True))')"
check_all both "5: before the fix, " ""

echo "STEP 6/7: update the same Services in place to this chart's, and look again"
K -n "$ns" apply -f "$work/svc-new.yaml" >/dev/null || die "this chart's Services were not applied"
check_all real "" "7: after the fix, "
cp_uid2="$(K -n "$ns" get pod "$name-0" -o jsonpath='{.metadata.uid}')"; cp_rc2="$(K -n "$ns" get pod "$name-0" -o jsonpath='{.status.containerStatuses[*].restartCount}')"
sts_after="$(K -n "$ns" get statefulset "$name" -o json | python3 -I -c 'import sys,json; d=json.load(sys.stdin); print(json.dumps([d["metadata"]["generation"], d["status"].get("updateRevision"), d["spec"]["template"]], sort_keys=True))')"
[ "$cp_uid" = "$cp_uid2" ] && [ "$cp_rc" = "$cp_rc2" ] && ok "6a: the control plane pod is the same pod ($cp_uid2) and did not restart" || bad "6a: the control plane pod changed: $cp_uid/$cp_rc -> $cp_uid2/$cp_rc2"
[ "$sts_before" = "$sts_after" ] && ok "6b: the control plane's StatefulSet (generation, revision, pod template) is unchanged by the Service update" || bad "6b: the StatefulSet changed"

echo "STEP 7b: the authn Service still answers, from the real pod only"
auth="$(awk -F'\t' '$1 ~ /-authn$/ {print $1}' "$work/plan.tsv")"
aport="$(K -n "$ns" get svc "$auth" -o jsonpath='{.spec.ports[0].port}')"
answers=""
for _ in $(seq 1 30); do
  r1="$(K -n "$ns" exec probe -- wget -qO- -T 3 "http://$auth:$aport/" 2>&1 | tr -d '\n' || true)"
  answers="$answers $r1"
done
a="$(tr ' ' '\n' <<<"$answers" | { grep -v '^$' || true; } | sort | uniq -c | tr '\n' ';')"
j="$(awk -F'\t' '$1 ~ /-authn$/ {print NR}' "$work/plan.tsv")"
nreal="$(tr ' ' '\n' <<<"$answers" | { grep -cx "real-$j" || true; })"
if [ "$nreal" = 30 ]; then ok "7b: 30 requests to $auth:$aport were all answered by the real pod ($a)"; else
  bad "7b: answers of $auth: $a"
  K -n "$ns" get pod "$(hn "real-$j" krateo-system)" -o wide 2>&1 | head -3
  K -n "$ns" logs "$(hn "real-$j" krateo-system)" 2>&1 | tail -5
  K -n "$ns" exec probe -- wget -qO- -T 3 "http://$(K -n "$ns" get pod "$(hn "real-$j" krateo-system)" -o jsonpath='{.status.podIP}'):8080/" 2>&1 | head -3
fi

planned=$((10 + 2 * svc_count))
[ "$passes" = "$planned" ] || { echo "FAIL: $passes assertions passed, $planned were planned"; fail=1; }
[ "$fail" = "0" ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
