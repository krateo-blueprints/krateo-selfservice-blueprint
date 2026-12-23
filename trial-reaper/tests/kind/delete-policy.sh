#!/usr/bin/env bash
# Live test of the reaper's delete and strip policy (templates/delete-policy.yaml) on a throw-away kind cluster. Run by
# .github/workflows/trial-reaper-delete-policy.yaml. The cluster lives and dies inside this script (create, test, delete by exact name, trap);
# it writes only its own kubeconfig. It reads no Secret of any real cluster: the Secrets it makes hold made-up strings, and only the API's answers are read,
# except the session Secret that the strip leaves behind, which is read to hand to authn's own guard test (step 6).
# The deletes and patches are made AS the reaper's ServiceAccount (impersonation by the cluster admin of the throw-away cluster), so RBAC and admission are both real.
# Needs kind, kubectl, helm, docker; step 6 also git and the Docker Hub golang image, and the module proxy. Env: KIND_NODE_IMAGE (default pinned by digest),
# AUTHN_TAG (default 0.80.0, the authn release whose guard is read), SKIP_AUTHN=1 to leave step 6 out.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="deletepol-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
NS=krateo-system
cleanup() { rc=$?; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; exit "$rc"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
AS=(--as="system:serviceaccount:$NS:trial-reaper")
fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }
# mk NAME [LABEL=VAL] [GROUPS]: an empty Secret with the identity metadata authn writes
mk() { K -n "$NS" create secret generic "$1" >/dev/null
       [ -z "${2:-}" ] || K -n "$NS" label secret "$1" "$2" >/dev/null
       [ -z "${3:-}" ] || K -n "$NS" annotate secret "$1" "authn.krateo.io/groups=$3" >/dev/null; }
# mkfull USER [LABEL=VAL] [GROUPS]: <USER>-clientconfig as authn writes a person's session: claim, username, strategy, groups, and made-up credential strings
mkfull() { cat <<YAML | K -n "$NS" apply -f - >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations:
    authn.krateo.io/strategy: oidc
    authn.krateo.io/username: $1
    authn.krateo.io/claim: '["oidc","https://idp.example","sub-$1"]'
    authn.krateo.io/groups: "${3:-dev}"
stringData:
  client-certificate-data: PLANTED-CERT-VALUE
  client-key-data: PLANTED-KEY-VALUE
  certificate-authority-data: Y2E=
  server-url: aHR0cHM6Ly9rOHM=
YAML
}
mkfull_noclaim() { mkfull "$1" "${2:-}" "${3:-}"; K -n "$NS" annotate secret "$1-clientconfig" authn.krateo.io/claim- >/dev/null; }
exists() { K -n "$NS" get secret "$1" >/dev/null 2>&1; }
HUMAN=authn.krateo.io/principal=human
allowed() { # allowed NAME: the reaper deletes it
  K -n "$NS" delete secret "$1" "${AS[@]}" >"$work/out" 2>&1 || { cat "$work/out"; fail "the reaper could not delete $1, which the policy allows"; }
  ! exists "$1" || fail "$1 is still there after an allowed delete"; }
refused() { # refused NAME: the reaper's delete is refused by the policy, the Secret stays
  if K -n "$NS" delete secret "$1" "${AS[@]}" >"$work/out" 2>&1; then fail "the reaper deleted $1, which the policy must refuse"; fi
  grep -q "ValidatingAdmissionPolicy 'trial-reaper-delete'" "$work/out" || { cat "$work/out"; fail "the delete of $1 was refused, but not by the policy"; }
  exists "$1" || fail "$1 is gone after a refused delete"; }

cp -R "$here" "$work/reaper"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/reaper/Chart.yaml"
docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K create namespace "$NS" >/dev/null
K apply -f - >/dev/null <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: selfservicekrateoes.composition.krateo.io}
spec:
  group: composition.krateo.io
  names: {kind: SelfserviceKrateo, plural: selfservicekrateoes, singular: selfservicekrateo}
  scope: Namespaced
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
YAML
H install trial-reaper "$work/reaper" -n "$NS" -f "$work/reaper/ci/render-values.yaml" --set reloginPolicy.enabled=false --set creditSync.enabled=false >/dev/null
# the policy is evaluated once its type check has run: wait until a delete of a name it refuses is refused by it
i=0; while :; do
  mk canary 2>/dev/null || true
  out="$(K -n "$NS" delete secret canary "${AS[@]}" 2>&1 || true)"
  case "$out" in *"ValidatingAdmissionPolicy 'trial-reaper-delete'"*) break ;; esac
  K -n "$NS" delete secret canary --ignore-not-found >/dev/null
  i=$((i+1)); [ "$i" -lt 60 ] || fail "the policy did not become active in 2 minutes: $out"; sleep 2
done
K -n "$NS" delete secret canary --ignore-not-found >/dev/null
pass "the policy is bound: a delete of an unrelated Secret by the reaper is refused with the policy's message"

echo "== the reaper may delete a tenant's key and a person's step-up Secret"
mk acme-llm-client-key; mk acme-llm-client-key-b
mk alice-clientconfig-stepup "$HUMAN" $'dev\nops'
for n in acme-llm-client-key acme-llm-client-key-b alice-clientconfig-stepup; do allowed "$n"; done
pass "a tenant's two client keys and a person's step-up Secret are deleted"

echo "== the reaper may no longer delete a person's session Secret: it holds the name claim"
mkfull alice "$HUMAN" dev
refused alice-clientconfig
pass "the delete of a person's session Secret is refused, and it is still there"

echo "== the reaper may not delete an administrator's, a machine's, an unmarked or any other Secret"
mk root-clientconfig "$HUMAN" "admins"
mk root-clientconfig-stepup "$HUMAN" $'dev\nadmins'
mk slash-clientconfig "$HUMAN" "/admins"                   # the full group path, as on a cluster whose identity source sends "/admins"
mk slash2-clientconfig "$HUMAN" $'dev\n/admins'
mk slash2-clientconfig-stepup "$HUMAN" $'/admins\ndev'
mk robot-clientconfig authn.krateo.io/principal=service "dev"
mk bare-clientconfig "" "dev"
mk unlabelled-clientconfig
mk other-secret; mk acme-llm-client-key-c; mk platform-credentials
for n in root-clientconfig root-clientconfig-stepup slash-clientconfig slash2-clientconfig slash2-clientconfig-stepup robot-clientconfig bare-clientconfig unlabelled-clientconfig other-secret acme-llm-client-key-c platform-credentials; do refused "$n"; done
pass "an administrator's session (alone or among other groups, as \"admins\" and as \"/admins\"), a machine's, an unlabelled one and three other names are all refused, and all are still there"

echo "== the strip: the one change the reaper may make to a session Secret"
# the patch is built by the reaper's own code: the python between the strip-patch markers of files/trial-teardown.sh
awk '/# BEGIN strip-patch/{f=1} f&&/<<.PY.$/{p=1;next} p&&/^PY$/{exit} p' "$here/files/trial-teardown.sh" > "$work/strip.py"
[ -s "$work/strip.py" ] || fail "could not extract the strip patch builder from trial-teardown.sh"
# the six fields the reaper asks for (the same jsonpath string the teardown uses), and, for the checks below only, the throw-away Secret whole
JP="$(sed -n "s/^  JP='\(.*\)'\$/\1/p" "$here/files/trial-teardown.sh")"
[ -n "$JP" ] || fail "could not read the reaper's jsonpath from trial-teardown.sh"
K -n "$NS" get secret alice-clientconfig -o "$JP" > "$work/alice-before.tsv"
K -n "$NS" get secret alice-clientconfig -o json > "$work/alice-before.json"
# planted: the Secret was made with kubectl apply, so last-applied-configuration holds the whole object, data included
python3 -c 'import json,sys; a=json.load(open(sys.argv[1]))["metadata"]["annotations"]["kubectl.kubernetes.io/last-applied-configuration"]; sys.exit(0 if "PLANTED-KEY-VALUE" in a else 1)' "$work/alice-before.json" || fail "the planted value is not in last-applied-configuration: the test would prove nothing"
python3 "$work/strip.py" "$work/alice-before.tsv" > "$work/alice.patch"
case "$(cat "$work/alice.patch")" in \{*) ;; *) fail "the patch builder answered: $(cat "$work/alice.patch")" ;; esac
patched() { K -n "$NS" patch secret "$1" "${AS[@]}" --type merge -p "$2" >"$work/out" 2>&1; }
refused_patch() { # refused_patch NAME PATCH WHAT
  if patched "$1" "$2"; then fail "the reaper's patch ($3) of $1 was admitted"; fi
  grep -q "ValidatingAdmissionPolicy 'trial-reaper-delete'" "$work/out" || { cat "$work/out"; fail "the patch ($3) of $1 was refused, but not by the policy"; }; }
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; MARK="authn.krateo.io/credential-stripped-at"
# each of these is a way a taken-over reaper could misuse the update right; none may pass
refused_patch alice-clientconfig '{"metadata":{"annotations":{"'$MARK'":"'$now'"}}}' "marks the time but leaves the certificate and key"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null}}' "removes the certificate and key but sets no marker"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"'$MARK'":"'$now'"}}}' "strips the credential but leaves last-applied-configuration, which holds the old contents"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'","authn.krateo.io/claim":"[\"oidc\",\"https://idp.example\",\"sub-mallory\"]"}}}' "changes the claim"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'","authn.krateo.io/username":"bob"}}}' "changes the username"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'","authn.krateo.io/groups":"admins"}}}' "changes the groups"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'","extra":"x"}}}' "adds an annotation"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'","authn.krateo.io/groups":null}}}' "removes the groups"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null,"certificate-authority-data":"b3RoZXI="},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'"}}}' "rewrites another key of data"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null,"extra":"eA=="},"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'"}}}' "adds a key to data"
refused_patch alice-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"labels":{"authn.krateo.io/principal":null},"annotations":{"kubectl.kubernetes.io/last-applied-configuration":null,"'$MARK'":"'$now'"}}}' "removes the person label"
for n in root-clientconfig robot-clientconfig bare-clientconfig unlabelled-clientconfig other-secret; do refused_patch "$n" "$(cat "$work/alice.patch" | python3 -c 'import json,sys; p=json.load(sys.stdin); p.pop("metadata",None); p["metadata"]={"annotations":{"'$MARK'":"'$now'"}}; print(json.dumps(p))')" "the strip itself, on a Secret that is not a person's session"; done
mkfull_noclaim dora "$HUMAN" dev
refused_patch dora-clientconfig '{"data":{"client-certificate-data":null,"client-key-data":null},"metadata":{"annotations":{"'$MARK'":"'$now'"}}}' "strips a Secret that holds no claim"
mk bob-clientconfig-stepup "$HUMAN" dev
refused_patch bob-clientconfig-stepup '{"metadata":{"annotations":{"'$MARK'":"'$now'"}}}' "patches a step-up Secret"
mkfull alice2 "$HUMAN" dev; refused alice2-clientconfig
mkfull_noclaim dora2 "$HUMAN" dev; allowed dora2-clientconfig
mk dora3-clientconfig "" dev; refused dora3-clientconfig
mkfull_noclaim rootnc "$HUMAN" admins; refused rootnc-clientconfig
pass "a session Secret with a claim cannot be deleted by the reaper, one without a claim can (when it is a person's)"
pass "eleven other changes to the person's session Secret, and the strip of seven Secrets that are not a person's session or hold no claim, are refused by the policy"
K -n "$NS" get secret alice-clientconfig -o json | python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]; sys.exit(0 if "client-certificate-data" in d and "client-key-data" in d else 1)' || fail "a refused patch changed the Secret"
patched alice-clientconfig "$(cat "$work/alice.patch")" || { cat "$work/out"; fail "the reaper's own strip was refused"; }
# the throw-away cluster's own made-up Secret, read whole only here, for the check below and for authn's guard test (step 6)
K -n "$NS" get secret alice-clientconfig -o json > "$work/stripped.json"
python3 - "$work/stripped.json" "$work/alice-before.json" <<'PY' || fail "the stripped Secret is not what the strip must leave"
import json, sys
a = json.load(open(sys.argv[1])); b = json.load(open(sys.argv[2]))
d, ad, bd = a["data"], a["metadata"]["annotations"], dict(b["metadata"]["annotations"])
assert bd.pop("kubectl.kubernetes.io/last-applied-configuration") and "kubectl.kubernetes.io/last-applied-configuration" not in ad   # the old contents are gone with it
assert "client-certificate-data" not in d and "client-key-data" not in d
import base64
assert base64.b64decode(d["certificate-authority-data"]) == b"Y2E=" and base64.b64decode(d["server-url"]) == b"aHR0cHM6Ly9rOHM="   # what mkfull wrote, unchanged
assert ad.pop("authn.krateo.io/credential-stripped-at")
assert ad == bd, (ad, bd)
assert a["metadata"]["labels"] == b["metadata"]["labels"] and a["metadata"]["uid"] == b["metadata"]["uid"]
assert "PLANTED" not in json.dumps(a), "the planted value is still in the Secret"
PY
pass "the reaper's own strip is admitted: certificate and key gone, the marker added, claim, username, groups, labels, the cluster's address and the uid unchanged"
patched alice-clientconfig "$(cat "$work/alice.patch")" >/dev/null 2>&1 || true
K -n "$NS" get secret alice-clientconfig -o "$JP" > "$work/alice-after.tsv"
python3 "$work/strip.py" "$work/alice-after.tsv" | grep -qx done || fail "a second pass over the stripped Secret does not say done"
pass "a second pass sees a stripped Secret and writes nothing"

echo "== control: the policy binds the reaper only"
K -n "$NS" delete secret root-clientconfig other-secret >/dev/null || fail "the cluster admin was refused"
pass "the cluster admin deletes the same kinds of Secret"

echo "== planted: without the binding the same delete goes through"
K delete validatingadmissionpolicybinding trial-reaper-delete >/dev/null
i=0; until K -n "$NS" delete secret platform-credentials "${AS[@]}" >/dev/null 2>&1; do i=$((i+1)); [ "$i" -lt 30 ] || fail "with the binding removed the reaper's delete was still refused: the refusals above are not the policy's doing alone"; sleep 2; done
pass "with the binding removed the reaper's delete of platform-credentials succeeds: the refusals come from the bound policy"
i=0; until patched robot-clientconfig '{"metadata":{"annotations":{"x":"y"}}}'; do i=$((i+1)); [ "$i" -lt 30 ] || fail "with the binding removed the reaper's patch was still refused"; sleep 2; done
pass "with the binding removed the reaper's patch of a machine's session succeeds too: the update refusals are the policy's doing alone"

echo "== authn's own guard, on the Secret the strip left: the same identity gets back in, another does not"
if [ "${SKIP_AUTHN:-}" = 1 ]; then echo "SKIP: step 6 left out (SKIP_AUTHN=1)"; else
  git clone -q --depth 1 --branch "${AUTHN_TAG:-0.80.0}" https://github.com/krateo-platformops/authn "$work/authn"
  cp "$here/tests/authn/trial_return_test.go" "$work/authn/go/authn/internal/helpers/kube/config/zz_trial_return_test.go"
  docker run --rm -v "$work/authn":/src -v "$work/stripped.json":/in/stripped.json:ro -e TRIAL_STRIPPED_SECRET=/in/stripped.json -w /src/go/authn \
    docker.io/library/golang:1.26 go test ./internal/helpers/kube/config -run TestTrialReaperStrippedSecretReturn -count=1 -v 2>&1 | tail -20 | tee "$work/go.out"
  grep -q '^ok ' "$work/go.out" || fail "authn's guard test did not pass on the stripped Secret"
  pass "authn ${AUTHN_TAG:-0.80.0}'s name guard admits the same identity on the stripped Secret, refuses another as name_claimed, and refuses the person as name_bound once the Secret is gone"
fi
echo "all passed"
