#!/usr/bin/env bash
# Proof for moving a child's Keycloak stack from the profile's init-helm releases to the child installer's keycloak feature
# (docs/child-keycloak-one-source.md), on a throw-away kind cluster created and deleted inside this script. Run by
# .github/workflows/child-keycloak-source-kind.yaml.
#
# What is real: the OLD stack as a child runs it today (CloudNativePG chart 0.24.0 as release `cnpg`, keycloak-operator 0.1.3, the
# keycloak chart 0.1.3 as release `keycloak` with the values child-sso-federation passes, Keycloak 26.6.3), the NEW pins the installer's
# keycloak feature brings (cloudnative-pg chart 0.29.1 as release `cloudnative-pg`, keycloak-operator 0.11.0, keycloak 0.11.0, Keycloak
# 26.8.3), and the handover Job exactly as the chart renders it (its template and script are copied from chart/, not restated here).
# What is a stand-in: there is no vcluster and no Krateo core-provider, so the releases the child's installer creates through its
# composition controller are installed with `helm` under the names the installer gives them. What this therefore does not prove is listed
# in docs/child-keycloak-one-source.md (open questions).
#
# Proof, in order:
#   A  the old stack runs; a realm, a user (with a password) and three rows are written to its database
#   B  BARRIER: the new releases are refused while the CRDs still belong to the old ones (so a racing installer cannot start early)
#   C  the handover Job runs; the Cluster is the same object, its pods were not restarted by it, the old releases are gone
#   D  REVERT (before the new server starts): the CloudNativePG CRDs go back to the old release, and the old release installs again
#   E  the handover runs again (idempotent after a revert), then the new releases install; Keycloak 26.8.3 migrates the schema
#   F  the realm and the user are still there and the user still signs in with the same password and the same id; the three rows,
#      the Cluster's uid and its volume are unchanged; the dump taken by the Job restores into a throw-away database
# No password is printed: generated here, handed to the cluster by Secret or argument, never echoed.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
tools="${TOOLS_IMAGE:-mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887}"
cnpg_old="${CNPG_OLD:-0.24.0}"; cnpg_new="${CNPG_NEW:-0.29.1}"
kco_old="${KC_OPERATOR_OLD:-0.1.3}"; kco_new="${KC_OPERATOR_NEW:-0.11.0}"
kc_old="${KEYCLOAK_OLD:-0.1.3}"; kc_new="${KEYCLOAK_NEW:-0.11.0}"
oci=oci://ghcr.io/krateo-blueprints/charts
cluster="kcsrc-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
ns=krateo-system; db=keycloak-db; host=keycloak.dev.cmp.example.test
cleanup() {
  rc=$?
  [ -n "${pf:-}" ] && kill "$pf" >/dev/null 2>&1 || true
  if [ "$rc" -ne 0 ] && [ -s "$kc" ]; then
    echo "== state at failure"
    K -n "$ns" get pods,cluster.postgresql.cnpg.io,jobs,pvc 2>&1 | head -40 || true
    echo "-- Keycloak CR status"; K -n "$ns" get keycloaks.k8s.keycloak.org keycloak -o jsonpath='{.status}' 2>&1 | head -c 3000; echo
    echo "-- Cluster status"; K -n "$ns" get cluster.postgresql.cnpg.io "$db" -o jsonpath='{.status.phase} {.status.phaseReason} image={.status.image}' 2>&1; echo
    echo "-- keycloak-0"; K -n "$ns" describe pod keycloak-0 2>&1 | tail -25; K -n "$ns" logs keycloak-0 --tail=40 2>&1 | tail -40
    echo "-- operators"; for d in $(K -n "$ns" get deploy -o name 2>/dev/null); do echo "$d"; K -n "$ns" logs "$d" --tail=15 2>&1 | tail -15; done
    echo "-- events"; K -n "$ns" get events --sort-by=.lastTimestamp 2>&1 | tail -25
    for j in $(K -n "$ns" get job -o name 2>/dev/null); do echo "-- $j"; K -n "$ns" logs "$j" --tail=40 2>&1 | tail -40; done
  fi
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"
}
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; exit 1; }
pass() { echo "PASS: $1"; }
poll() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
sql() { K -n "$ns" exec "$(K -n "$ns" get pod -l "cnpg.io/cluster=$db,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}')" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
cr() { K -n "$ns" get cluster.postgresql.cnpg.io "$db" -o jsonpath="$1"; }
crd_owner() { K get crd "$1" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}'; }
kcadm() { K -n "$ns" exec keycloak-0 -- /opt/keycloak/bin/kcadm.sh "$@"; }
kc_ready() { [ "$(K -n "$ns" get keycloaks.k8s.keycloak.org keycloak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
kc_login() { kcadm config credentials --server http://localhost:8080 --realm master --user "$admin_user" --password "$admin_pass" >/dev/null; }
token_sub() { # token_sub: the `sub` of a password-grant token of the seeded user, empty when refused
  curl -s --max-time 30 -d client_id=probe -d grant_type=password -d username=handover-user --data-urlencode "password=$user_pw" \
    "http://127.0.0.1:18080/realms/krateo/protocol/openid-connect/token" | python3 -I -c '
import sys, json, base64
t = json.load(sys.stdin).get("access_token", "")
print(json.loads(base64.urlsafe_b64decode(t.split(".")[1] + "==")).get("sub", "") if t else "")'
}

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s >/dev/null
[ "$(K config current-context)" = "kind-$cluster" ] || die "wrong context"
K create namespace "$ns" >/dev/null

# The Job as the chart renders it: a one-template chart that includes the chart's own define and script.
mkdir -p "$work/render/templates" "$work/render/files"
cp "$root/chart/templates/_keycloak-handover.tpl" "$work/render/templates/"; cp "$root/chart/files/keycloak-handover.sh" "$work/render/files/"
printf 'apiVersion: v2\nname: render\nversion: 0.0.0\n' > "$work/render/Chart.yaml"
cat > "$work/render/templates/job.yaml" <<'T'
{{ include "selfservice-krateo.keycloakHandover" (list . .Values.ns .Values.image (dict "cluster" .Values.cluster "dumpSize" "1Gi" "mode" .Values.mode)) }}
T
render_job() { H template render "$work/render" --set ns="$ns" --set image="$tools" --set cluster="$db" --set mode="$1"; }
run_job() { # run_job <mode>: apply the rendered manifests, wait for the Job, return its exit state
  render_job "$1" | K apply -f - >/dev/null
  local j; j="$(K -n "$ns" get job -o name | grep "keycloak-handover-$1-" | head -1)"
  K -n "$ns" wait --for=condition=complete "$j" --timeout=600s >/dev/null || { K -n "$ns" logs "$j" --tail=60; return 1; }
  K -n "$ns" logs "$j" --tail=30 | sed 's/^/  | /'
  K -n "$ns" delete "$j" --wait=true >/dev/null   # the next run of the same mode is a new Job object, as a re-apply with a changed script would be
}

echo "== A: the old stack"
H repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
H install cnpg cnpg/cloudnative-pg --version "$cnpg_old" -n "$ns" --wait --timeout 8m >/dev/null
H install keycloak-operator "$oci/keycloak-operator" --version "$kco_old" -n "$ns" --set watchNamespaces="$ns" --wait --timeout 8m >/dev/null
user_pw="$(openssl rand -hex 12)"
# bootstrapAdmin.secret.create is false (as child-sso-federation sets it): the OPERATOR generates keycloak-initial-admin; a Secret made here collides with it (409)
cat > "$work/old-values.yaml" <<V
keycloak:
  name: keycloak
  instances: 1
  hostname: "https://$host"
  http: {httpEnabled: true, tlsSecretName: ""}
  ingress: {enabled: false}
  proxyHeaders: xforwarded
  additionalOptions:
    - {name: hostname-strict, value: "false"}
db:
  vendor: postgres
  database: keycloak
  provider: cloudnativepg
  cloudnativepg: {clusterName: $db, instances: 1, owner: keycloak, storage: {size: 2Gi}}
bootstrapAdmin:
  enabled: true
  secret: {create: false, name: keycloak-initial-admin}
V
H install keycloak "$oci/keycloak" --version "$kc_old" -n "$ns" -f "$work/old-values.yaml" --timeout 8m >/dev/null
poll 90 kc_ready || die "the old Keycloak is not Ready"
poll 60 K -n "$ns" get pod keycloak-0 || die "no keycloak-0"
old_server="$(K -n "$ns" get pod keycloak-0 -o jsonpath='{.spec.containers[0].image}')"
case "$old_server" in *26.6.*) pass "the old server is $old_server";; *) die "the old server is $old_server, not 26.6.x";; esac
# the operator's own admin Secret, read once and kept in memory: F signs in with it after the Secret itself is gone (see the NOTE in F)
admin_user="$(K -n "$ns" get secret keycloak-initial-admin -o jsonpath='{.data.username}' | base64 -d)"
admin_pass="$(K -n "$ns" get secret keycloak-initial-admin -o jsonpath='{.data.password}' | base64 -d)"
kc_login
kcadm create realms -s realm=krateo -s enabled=true >/dev/null
kcadm create clients -r krateo -s clientId=probe -s publicClient=true -s directAccessGrantsEnabled=true -s enabled=true >/dev/null
kcadm create users -r krateo -s username=handover-user -s enabled=true -s emailVerified=true -s email=handover@example.test -s firstName=Hand -s lastName=Over >/dev/null
kcadm set-password -r krateo --username handover-user --new-password "$user_pw"
user_id="$(kcadm get users -r krateo -q username=handover-user --fields id --format csv --noquotes | tr -d '\r')"
[ -n "$user_id" ] || die "no user id"
K -n "$ns" port-forward svc/keycloak-service 18080:8080 >/dev/null 2>&1 & pf=$!
poll 30 curl -sf --max-time 5 http://127.0.0.1:18080/realms/krateo || die "the old Keycloak does not serve the realm"
[ "$(token_sub)" = "$user_id" ] && pass "A: the user signs in on the old stack (sub = its id)" || die "the user cannot sign in on the old stack"
sql "create table handover_probe(id int primary key, note text); insert into handover_probe values (1,'a'),(2,'b'),(3,'c');" >/dev/null
users_before="$(sql "select count(*) from user_entity")"
uid_before="$(cr '{.metadata.uid}')"; pvc_before="$(K -n "$ns" get pvc "$db-1" -o jsonpath='{.metadata.uid}')"
pod_before="$(K -n "$ns" get pod "$db-1" -o jsonpath='{.metadata.uid}')"; image_before="$(cr '{.status.image}')"
echo "A: Cluster uid $uid_before, PostgreSQL image $image_before, $users_before users in the Keycloak database"

echo "== B: the barrier"
if H install cloudnative-pg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$cnpg_new" -n "$ns" > "$work/b1.log" 2>&1; then die "B: the new cloudnative-pg installed over CRDs of the old release"; fi
grep -q "invalid ownership metadata" "$work/b1.log" && pass "B: cloudnative-pg $cnpg_new is refused: invalid ownership metadata" || { cat "$work/b1.log"; die "B: refused, but not for ownership"; }
# keycloak-operator keeps its release name, so it would be an upgrade of the old release: refused for the same reason
if H upgrade keycloak-operator "$oci/keycloak-operator" --version "$kco_new" -n "$ns" --set watchNamespaces="$ns" > "$work/b2.log" 2>&1; then die "B: keycloak-operator $kco_new upgraded over unowned CRDs"; fi
grep -q "invalid ownership metadata" "$work/b2.log" && pass "B: keycloak-operator $kco_new is refused: invalid ownership metadata" || { cat "$work/b2.log"; die "B: refused, but not for ownership"; }

echo "== C: the handover"
run_job handover || die "C: the handover Job failed"
[ "$(K -n "$ns" get configmap keycloak-handover -o jsonpath='{.data.result}')" = moved ] && pass "C: marker written" || die "C: no marker"
[ "$(cr '{.metadata.uid}')" = "$uid_before" ] && pass "C: the Cluster is the same object" || die "C: the Cluster was replaced"
[ "$(K -n "$ns" get pod "$db-1" -o jsonpath='{.metadata.uid}')" = "$pod_before" ] && pass "C: the database pod was not restarted by the handover" || die "C: the database pod changed"
[ "$(cr '{.spec.imageName}')" = "$image_before" ] && pass "C: spec.imageName is pinned to the image the Cluster runs" || die "C: imageName not pinned"
! H status cnpg -n "$ns" >/dev/null 2>&1 && ! H status keycloak-operator -n "$ns" >/dev/null 2>&1 && pass "C: the old operator releases are gone" || die "C: an old release is still there"
[ "$(crd_owner clusters.postgresql.cnpg.io)" = cloudnative-pg ] && [ "$(crd_owner keycloaks.k8s.keycloak.org)" = keycloak-operator ] && pass "C: CRDs are stamped for the new releases" || die "C: CRD ownership"
[ "$(sql 'select count(*) from handover_probe')" = 3 ] && pass "C: the database still answers with its three rows (operator-less)" || die "C: rows"
K -n "$ns" get statefulset keycloak >/dev/null && pass "C: the Keycloak StatefulSet is still there" || die "C: Keycloak StatefulSet gone"

echo "== D: revert, before the new server has started"
run_job revert || die "D: the revert Job failed"
[ "$(crd_owner clusters.postgresql.cnpg.io)" = cnpg ] && pass "D: the CloudNativePG CRDs belong to the profile's release again" || die "D: ownership not reverted"
! K -n "$ns" get configmap keycloak-handover >/dev/null 2>&1 && pass "D: the marker is cleared" || die "D: marker left"
H install cnpg cnpg/cloudnative-pg --version "$cnpg_old" -n "$ns" --wait --timeout 8m >/dev/null && pass "D: the profile's cnpg release installs again" || die "D: cnpg does not reinstall"
[ "$(cr '{.metadata.uid}')" = "$uid_before" ] || die "D: the Cluster changed"

echo "== E: handover again, then the new releases"
run_job handover || die "E: the second handover failed"
H install cloudnative-pg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$cnpg_new" -n "$ns" --wait --timeout 8m >/dev/null || die "E: cloudnative-pg $cnpg_new"
H install keycloak-operator "$oci/keycloak-operator" --version "$kco_new" -n "$ns" --set watchNamespaces="$ns" --wait --timeout 8m >/dev/null || die "E: keycloak-operator $kco_new"
pass "E: the new operators install over the handed-over CRDs"
# the installer's composition upgrades the SAME release `keycloak`, with no bootstrapAdmin values (its schema does not declare them)
sed '/^bootstrapAdmin:/,$d' "$work/old-values.yaml" > "$work/new-values.yaml"
H upgrade keycloak "$oci/keycloak" --version "$kc_new" -n "$ns" -f "$work/new-values.yaml" --timeout 8m >/dev/null || die "E: keycloak $kc_new upgrade"
# the image change is a recreate update: wait for the new pod by its image, then for it to be ready (Ready is True on the old pod until the operator reacts)
new_pod() { K -n "$ns" get pod keycloak-0 -o jsonpath='{.spec.containers[0].image}' | grep -q ':26\.8\.\|krateo-keycloak:26\.8'; }
poll 120 new_pod || die "E: the Keycloak pod never moved to a 26.8 image"
poll 240 K -n "$ns" wait --for=condition=ready pod/keycloak-0 --timeout=5s || die "E: keycloak-0 not ready"
poll 60 kc_ready || die "E: the new Keycloak is not Ready"
new_server="$(K -n "$ns" get pod keycloak-0 -o jsonpath='{.spec.containers[0].image}')"
case "$new_server" in *26.8.*) pass "E: the new server is $new_server";; *) die "E: the new server is $new_server, not 26.8.x";; esac

echo "== F: what survived"
[ "$(cr '{.metadata.uid}')" = "$uid_before" ] && pass "F: the Cluster has the same uid" || die "F: Cluster uid changed"
[ "$(K -n "$ns" get pvc "$db-1" -o jsonpath='{.metadata.uid}')" = "$pvc_before" ] && pass "F: the data volume is the same object" || die "F: PVC changed"
[ "$(cr '{.status.image}')" = "$image_before" ] && pass "F: PostgreSQL runs the same image" || die "F: PostgreSQL image changed: $(cr '{.status.image}')"
echo "F: operator now $(K -n "$ns" get deploy cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}'); pod $(K -n "$ns" get pod "$db-1" -o jsonpath='{.metadata.uid}') (was $pod_before)"
[ "$(sql 'select count(*) from handover_probe')" = 3 ] && pass "F: the three rows are there" || die "F: rows lost"
[ "$(sql 'select count(*) from user_entity')" = "$users_before" ] && pass "F: the Keycloak database has the same number of users" || die "F: user count changed"
# What the move does to the admin Secret (measured, not asserted): the Keycloak CR now names keycloak-bootstrap-admin, and the operator
# removes the Secret it generated for the old name. The master admin itself is in the database.
for s in keycloak-initial-admin keycloak-bootstrap-admin; do
  if K -n "$ns" get secret "$s" >/dev/null 2>&1; then echo "NOTE: Secret $s exists after the move"; else echo "NOTE: Secret $s does NOT exist after the move"; fi
done
kc_login || die "F: the master admin of the old stack cannot sign in"
pass "F: the master admin of the old stack signs in with its old password (the database kept it)"
kcadm get realms/krateo --fields realm >/dev/null && pass "F: the realm krateo is there" || die "F: realm lost"
kill "$pf" 2>/dev/null || true
K -n "$ns" port-forward svc/keycloak-service 18080:8080 >/dev/null 2>&1 & pf=$!
poll 30 curl -sf --max-time 5 http://127.0.0.1:18080/realms/krateo || die "F: the new Keycloak does not serve the realm"
[ "$(token_sub)" = "$user_id" ] && pass "F: the user signs in with the same password and has the same id" || die "F: the user cannot sign in, or has another id"
kcadm get serverinfo --fields systemInfo/version --format csv --noquotes 2>/dev/null | grep -q '^26\.8\.' && pass "F: the server reports 26.8" || echo "NOTE: serverinfo version not read"

echo "== F2: the dump restores"
sql "create database restore_probe" >/dev/null
K -n "$ns" run dumpreader --image="$tools" --restart=Never --overrides='{"spec":{"containers":[{"name":"dumpreader","image":"'"$tools"'","command":["sleep","300"],"volumeMounts":[{"name":"d","mountPath":"/dump"}]}],"volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"keycloak-handover-dump"}}]}}' >/dev/null
K -n "$ns" wait --for=condition=ready pod/dumpreader --timeout=120s >/dev/null || die "F2: dump volume does not mount"
f="$(K -n "$ns" exec dumpreader -- sh -c 'ls /dump/*.dump')"
K -n "$ns" exec dumpreader -- cat "$f" | K -n "$ns" exec -i "$(K -n "$ns" get pod -l "cnpg.io/cluster=$db,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}')" -c postgres -- pg_restore -U postgres -d restore_probe --no-owner >/dev/null 2>&1 || true
[ "$(K -n "$ns" exec "$(K -n "$ns" get pod -l "cnpg.io/cluster=$db,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}')" -c postgres -- psql -U postgres -d restore_probe -At -c 'select count(*) from handover_probe')" = 3 ] \
  && pass "F2: the pre-handover dump restores into a new database (three rows)" || die "F2: the dump does not restore"
echo "ALL PASSED"
