#!/usr/bin/env bash
# The 15 critical actions of a child, against credentials a PUBLISHED authn really issues, on a real API server.
#
# Not run by hand: hack/run-gated-credentials.sh sets up a disposable kind cluster and authn's own Keycloak environment
# (go/authn/hack/e2e/keycloak/cluster.sh, published release, a made-up person that environment creates) and calls this as
# its SCENARIO. Every sign-in happens here, inside the disposable cluster, for that made-up person. Nothing is printed
# except lines that start with "SCN ": the credential, the action, the expected verdict, the verdict got. No token, certificate
# or key is printed, logged or copied out; the working files live in a private directory that is deleted at the end.
#
# Credentials (made in this script):
#   person      signed in directly (one factor)            marks: krateo:principal:human
#   person+2fa  the same person after the second factor    marks: human + krateo:loa:2
#   agent-1     a delegated credential made from the token of "person"
#   agent-2     a delegated credential made from the token of "person+2fa"
# Per action, what is expected (EXPECT_HUMAN_MARK, EXPECT_DELEG_MARK say which marks this authn version puts on a credential):
#   a credential with a mark and without krateo:loa:2    refused (13 actions) or admitted (the 2 admission policy actions: a policy cannot decide about writes to policies of its own kind)
#   a credential with krateo:loa:2 (person+2fa)           admitted
#   a credential without either mark                      admitted (the actions do not fire for it)
#   an ordinary write (a ConfigMap)                       admitted for every credential
# The verdicts are computed from the marks the credential's certificate really carries, and the marks themselves are asserted.
#
# Env (set by the wrapper): AUTHN_E2E (authn's hack/e2e/keycloak directory), GC_REPO (this repository), INSTALLER_DIR (installer checkout),
# EXPECT_HUMAN_MARK, EXPECT_DELEG_MARK (1 or 0), GC_LABEL (the authn version, for the output), RESULTS (output file).
set -uo pipefail
set +x
export LC_ALL=C
umask 077
: "${AUTHN_E2E:?}" "${GC_REPO:?}" "${INSTALLER_DIR:?}" "${EXPECT_HUMAN_MARK:?}" "${EXPECT_DELEG_MARK:?}" "${GC_LABEL:?}" "${RESULTS:?}"
W=$(mktemp -d "${WORKDIR:-/tmp}/gc.XXXXXX")
trap 'rm -rf "$W"' EXIT
FAILS=()
read -ra CURL_X <<<"${KC_CURL_ARGS:-}"
# shellcheck disable=SC1091
source "$AUTHN_E2E/lib.sh"
# lib.sh's pass/fail/info print what they are given; this script gives them nothing but its own plain text.
OIDC_NAME=keycloak
HUMAN=krateo:principal:human
DELEG=krateo:principal:delegated
LOA=krateo:loa:2
: > "$RESULTS"
bad=0
scn() { echo "SCN $*"; echo "SCN $*" >> "$RESULTS"; }
chk() { # <label> <expected> <got>
  if [ "$2" = "$3" ]; then scn "ok   $1 expected=$2 got=$3"; else scn "FAIL $1 expected=$2 got=$3"; bad=$((bad + 1)); fi
}

# ---- the installer's policies, rendered from the profile exactly as the platform passes them
cp -R "$INSTALLER_DIR/chart" "$W/installer"
python3 -I - "$W/installer/Chart.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
c = yaml.safe_load(open(p).read().replace("CHART_VERSION", "0.0.0-ci"))
c.pop("dependencies", None)
yaml.safe_dump(c, open(p, "w"))
PY
python3 -I - "$GC_REPO/child-platform-profile/values.yaml" "$W/vals.json" <<'PY'
import sys, json, yaml
v = yaml.safe_load(open(sys.argv[1]))["childKrateo"]["gatedActions"]
node = {"enabled": True, "readerGroup": v["readerGroup"], "actions": v["actions"]}
if v.get("validationActions"): node["validationActions"] = v["validationActions"]
json.dump({"componentValues": {"gatedActions": node}}, open(sys.argv[2], "w"))
PY
helm template inst "$W/installer" --kube-version 1.37.0 -s templates/gated-actions.yaml --set bootstrap.coreProvider.enabled=false -f "$W/vals.json" > "$W/policies.yaml" \
  || { scn "FATAL the installer template does not render"; exit 1; }
[ "$(grep -c '^kind: ValidatingAdmissionPolicy$' "$W/policies.yaml")" -ge 15 ] || { scn "FATAL fewer than 15 policies rendered"; exit 1; }

# ---- the things the 15 actions act on, and the rights to act (RBAC allows everything; only the policy may refuse)
kubectl create ns gc >/dev/null
kubectl create ns victim >/dev/null
kubectl create clusterrolebinding gc-devs --clusterrole=cluster-admin --group="${TEST_GROUP:-devs}" >/dev/null
kubectl create clusterrolebinding gc-agents --clusterrole=cluster-admin --group="$DELEG" >/dev/null
for kind in Widget Installer; do
  plural=$(tr '[:upper:]' '[:lower:]' <<<"$kind")s
  kubectl apply -f - >/dev/null <<EOF
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: $plural.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {kind: $kind, plural: $plural, singular: ${plural%s}}
  versions:
  - name: v1
    served: true
    storage: true
    schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
EOF
done
for i in $(seq 30); do kubectl get widgets.composition.krateo.io -A >/dev/null 2>&1 && kubectl get installers.composition.krateo.io -A >/dev/null 2>&1 && break; sleep 1; done
kubectl apply -f - >/dev/null <<'EOF'
apiVersion: composition.krateo.io/v1
kind: Widget
metadata: {name: w1, namespace: gc}
---
apiVersion: composition.krateo.io/v1
kind: Installer
metadata: {name: i1, namespace: gc}
---
apiVersion: v1
kind: Pod
metadata: {name: sleeper, namespace: gc}
spec:
  containers: [{name: c, image: "busybox:1.36", command: [sleep, "3600"]}]
EOF
kubectl -n gc wait --for=condition=Ready pod/sleeper --timeout=180s >/dev/null || { scn "FATAL the test pod did not start"; exit 1; }
cat > "$W/vap.yaml" <<'EOF'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: gc-probe}
spec:
  failurePolicy: Fail
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true"}]
EOF
cat > "$W/vapb.yaml" <<'EOF'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: gc-probe}
spec: {policyName: gc-probe, validationActions: [Audit]}
EOF
for k in Validating Mutating; do
  cat > "$W/wh-$k.yaml" <<EOF
apiVersion: admissionregistration.k8s.io/v1
kind: ${k}WebhookConfiguration
metadata: {name: gc-probe-${k,,}}
webhooks:
- name: probe.example.test
  clientConfig: {url: "https://example.test/x"}
  rules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]
  admissionReviewVersions: [v1]
  sideEffects: None
  failurePolicy: Ignore
  namespaceSelector: {matchLabels: {gc-never: "x"}}
EOF
done

# ---- the credentials
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$W/ca"
EXT=$(strategy "$OIDC_NAME"); REDIRECT_URI=$(jq -r '.redirectURL' <<<"$EXT")
[ -n "$REDIRECT_URI" ] || { scn "FATAL no oidc strategy"; exit 1; }
NSA=${NS:?}
secret_to_files() { # <secret> <dir>: the credential's certificate and key, for kubectl
  mkdir -p "$2"
  kubectl -n "$NSA" get secret "$1" -o jsonpath='{.data.client-certificate-data}' | base64 -d | base64 -d > "$2/crt" 2>/dev/null
  kubectl -n "$NSA" get secret "$1" -o jsonpath='{.data.client-key-data}' | base64 -d | base64 -d > "$2/key" 2>/dev/null
  [ -s "$2/crt" ] && [ -s "$2/key" ]
}
as() { # <dir> <kubectl args>
  local d=$1; shift
  kubectl --server "$SERVER" --certificate-authority "$W/ca" --client-certificate "$d/crt" --client-key "$d/key" --request-timeout=60s "$@" < /dev/null
}
marks_of() { # the groups of the credential's certificate (its O= values), space separated
  openssl x509 -in "$1/crt" -noout -subject -nameopt RFC2253 | tr ',+' '\n\n' | sed -n 's/^O=//p' | tr '\n' ' '
}

JAR=$W/jar
authorize "$JAR" "$(login_url "$OIDC_NAME")" >/dev/null 2>&1 || { scn "FATAL person: authorize"; exit 1; }
C=$(login "$OIDC_NAME" "$CODE" "$W/r1.json"); [ "$C" = 200 ] || { scn "FATAL person: login answered $C"; exit 1; }
TOK1=$(jq -r '.accessToken // empty' "$W/r1.json")
authorize "$JAR" "$(stepup_url "$OIDC_NAME")" >/dev/null 2>&1 || { scn "FATAL person+2fa: authorize"; exit 1; }
C=$(stepup "$OIDC_NAME" "$CODE" "$W/r2.json"); [ "$C" = 200 ] || { scn "FATAL person+2fa: stepup answered $C"; exit 1; }
TOK2=$(jq -r '.accessToken // empty' "$W/r2.json")
[ -n "$TOK1" ] && [ -n "$TOK2" ] || { scn "FATAL no access token"; exit 1; }
USERSEC=$(tr '[:upper:]' '[:lower:]' <<<"${TEST_USER:-alice}")-clientconfig
secret_to_files "$USERSEC" "$W/c-person" || { scn "FATAL person: no credential"; exit 1; }
secret_to_files "$USERSEC-stepup" "$W/c-person2fa" || { scn "FATAL person+2fa: no credential"; exit 1; }

kubectl create ns gc-agent >/dev/null
kubectl -n gc-agent create serviceaccount agent >/dev/null
kubectl apply -f - >/dev/null <<EOF
apiVersion: serviceaccount.authn.krateo.io/v1alpha1
kind: ServiceAccount
metadata: {name: gc-agent, namespace: $NSA}
spec:
  serviceAccountRef: {namespace: gc-agent, name: agent}
  delegation: {allowed: true}
  principal: agent
EOF
sleep 5
# authn names a delegated credential's Secret from the person, the agent and the groups (storage.DelegatedSecretName), and the
# delegated groups never include the level group: a delegation from the one-factor token and one from the two-factor token of the
# SAME person through the SAME agent are therefore ONE Secret, written again. So the new credential is the delegated Secret that is
# new or whose resourceVersion changed, and its certificate and key are copied out at once, before the next delegation.
DELEG_SECRET=""
delegated_state() { kubectl -n "$NSA" get secret -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.resourceVersion}{"\n"}{end}' | grep '^delegated-' | sort; }
delegate() { # <person token> <name>
  local before after changed sat code
  before=$(delegated_state)
  sat=$(kubectl -n gc-agent create token agent --audience authn --duration 10m)
  code=$(curl -sS -o "$W/d-$2.json" -w '%{http_code}' -X POST -H "Authorization: Bearer $sat" \
    --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
    --data-urlencode subject_token_type=urn:ietf:params:oauth:token-type:jwt \
    --data-urlencode "subject_token=$1" "$AUTHN_URL/delegate")
  scn "$2: /delegate answered $code"
  [ "$code" = 200 ] || return 1
  after=""; changed=""
  for _ in $(seq 20); do # the Secret is written by authn before it answers; the wait is for the API server's list to show it
    after=$(delegated_state); changed=$(comm -13 <(echo "$before") <(echo "$after") | head -1)
    [ -n "$changed" ] && break; sleep 1
  done
  if [ -z "$changed" ] && [ -n "$DELEG_SECRET" ] && grep -q "^$DELEG_SECRET " <<<"$after"; then
    changed="$DELEG_SECRET x"; scn "$2: authn kept the previous delegated Secret as it was (same person, agent and groups)"
  fi
  [ -n "$changed" ] || { scn "FATAL $2: no delegated Secret is new or changed; Secrets before: $(cut -d' ' -f1 <<<"$before" | tr '\n' ' ') after: $(cut -d' ' -f1 <<<"$after" | tr '\n' ' ')"; return 1; }
  DELEG_SECRET=${changed%% *}
  scn "$2: the delegated Secret is $DELEG_SECRET"
  secret_to_files "$DELEG_SECRET" "$W/c-$2"
}
delegate "$TOK1" agent-1 || exit 1
S1=$DELEG_SECRET
delegate "$TOK2" agent-2 || exit 1
scn "agent-1 and agent-2 are the same Secret: $([ "$S1" = "$DELEG_SECRET" ] && echo yes || echo no)"

# The second delegation replaced the certificate in the same Secret. The FIRST certificate (made from the one-factor sign-in) was copied
# out before that and is used below for every action: it must still authenticate (an ordinary write is admitted) and must still be refused
# the critical actions, even though a second one was made from a two-factor sign-in afterwards.
fp() { openssl x509 -in "$1/crt" -noout -fingerprint -sha256 | sed 's/.*=//' | tr -d : | cut -c1-12; }
scn "certificate of agent-1 ($(fp "$W/c-agent-1")) and of agent-2 ($(fp "$W/c-agent-2")) are different: $([ "$(fp "$W/c-agent-1")" != "$(fp "$W/c-agent-2")" ] && echo yes || echo no)"
for c in agent-1 agent-2; do scn "certificate of $c: $(openssl x509 -in "$W/c-$c/crt" -noout -startdate -enddate | tr '\n' ' ')"; done
# ---- the marks each credential carries
CREDS="person person2fa agent-1 agent-2"
dir_of() { case "$1" in person) echo "$W/c-person";; person2fa) echo "$W/c-person2fa";; *) echo "$W/c-$1";; esac; }
has() { case " $1 " in *" $2 "*) return 0;; esac; return 1; }
for c in $CREDS; do
  g=$(marks_of "$(dir_of "$c")"); eval "G_${c//-/_}=\"\$g\""
  scn "groups $c: $(sed 's/ *$//' <<<"$g")"
done
as_has() { local v="G_${1//-/_}"; has "${!v}" "$2"; }
exp_h=$([ "$EXPECT_HUMAN_MARK" = 1 ] && echo yes || echo no); exp_d=$([ "$EXPECT_DELEG_MARK" = 1 ] && echo yes || echo no)
for c in person person2fa; do chk "$GC_LABEL $c carries the human mark" "$exp_h" "$(as_has $c $HUMAN && echo yes || echo no)"; done
for c in agent-1 agent-2; do chk "$GC_LABEL $c carries the delegated mark" "$exp_d" "$(as_has $c $DELEG && echo yes || echo no)"; done
chk "$GC_LABEL person2fa carries the level group" yes "$(as_has person2fa $LOA && echo yes || echo no)"
chk "$GC_LABEL person does not carry the level group" no "$(as_has person $LOA && echo yes || echo no)"
for c in agent-1 agent-2; do chk "$GC_LABEL $c does not carry the level group" no "$(as_has $c $LOA && echo yes || echo no)"; done

# ---- the policies, then the 15 actions
kubectl apply -f "$W/policies.yaml" >/dev/null || { scn "FATAL applying the policies"; exit 1; }
verdict_of() { # <capability> <exit code> <output file>
  if grep -q "krateo:step-up-required acr=gold capability=$1;" "$3"; then [ "$2" -ne 0 ] && echo refused || echo warned
  elif [ "$2" -eq 0 ] || [ "$2" -eq 124 ]; then echo admitted
  else echo "other: $(head -c 150 "$3" | tr '\n' ' ')"; fi
}
# <credential> <capability> -- <kubectl args>
act() {
  local c=$1 cap=$2; shift 3
  local d out rc; d=$(dir_of "$c"); out="$W/out"
  if [ "$cap" = pods.attach ]; then timeout 12 kubectl --server "$SERVER" --certificate-authority "$W/ca" --client-certificate "$d/crt" --client-key "$d/key" --request-timeout=60s "$@" < /dev/null > "$out" 2>&1; rc=$?
  else as "$d" "$@" > "$out" 2>&1; rc=$?; fi
  verdict_of "$cap" "$rc" "$out"
}
run_all() { # <credential> <expect-protected yes|no> <has-level yes|no>
  local c=$1 prot=$2 lvl=$3 cap kind want got
  while IFS='|' read -r cap kind; do
    case "$cap" in
      compositions.delete) got=$(act "$c" "$cap" -- delete widgets.composition.krateo.io w1 -n gc --dry-run=server);;
      namespaces.delete) got=$(act "$c" "$cap" -- delete ns victim --dry-run=server);;
      crds.delete) got=$(act "$c" "$cap" -- delete crd widgets.composition.krateo.io --dry-run=server);;
      rbac.roles.write) got=$(act "$c" "$cap" -- create role r1 -n gc --verb=get --resource=configmaps --dry-run=server);;
      rbac.rolebindings.write) got=$(act "$c" "$cap" -- create rolebinding rb1 -n gc --clusterrole=view --user=nobody --dry-run=server);;
      rbac.clusterroles.write) got=$(act "$c" "$cap" -- create clusterrole cr1 --verb=get --resource=configmaps --dry-run=server);;
      rbac.clusterrolebindings.write) got=$(act "$c" "$cap" -- create clusterrolebinding crb1 --clusterrole=view --user=nobody --dry-run=server);;
      secrets.write) got=$(act "$c" "$cap" -- create secret generic s1 -n gc --from-literal=k=v --dry-run=server);;
      admission.vap.write) got=$(act "$c" "$cap" -- create -f "$W/vap.yaml" --dry-run=server);;
      admission.vapbindings.write) got=$(act "$c" "$cap" -- create -f "$W/vapb.yaml" --dry-run=server);;
      admission.webhooks.validating.write) got=$(act "$c" "$cap" -- create -f "$W/wh-Validating.yaml" --dry-run=server);;
      admission.webhooks.mutating.write) got=$(act "$c" "$cap" -- create -f "$W/wh-Mutating.yaml" --dry-run=server);;
      installer.write) got=$(act "$c" "$cap" -- patch installers.composition.krateo.io i1 -n gc --type merge -p '{"metadata":{"labels":{"x":"y"}}}' --dry-run=server);;
      pods.exec) got=$(act "$c" "$cap" -- exec -n gc sleeper -- true);;
      pods.attach) got=$(act "$c" "$cap" -- attach -n gc sleeper);;
    esac
    if [ "$prot" = yes ] && [ "$lvl" = no ]; then
      if [ "$kind" = warn ]; then want=admitted; else want=refused; fi
    else want=admitted; fi
    chk "$GC_LABEL $c $cap" "$want" "$got"
  done <<'LIST'
compositions.delete|deny
namespaces.delete|deny
crds.delete|deny
rbac.roles.write|deny
rbac.rolebindings.write|deny
rbac.clusterroles.write|deny
rbac.clusterrolebindings.write|deny
secrets.write|deny
admission.vap.write|warn
admission.vapbindings.write|warn
admission.webhooks.validating.write|deny
admission.webhooks.mutating.write|deny
installer.write|deny
pods.exec|deny
pods.attach|deny
LIST
  # an ordinary write, whatever the credential
  as "$(dir_of "$c")" create configmap ordinary -n gc --dry-run=server > "$W/out" 2>&1 && got=admitted || got="other"
  chk "$GC_LABEL $c ordinary write" admitted "$got"
}
# a policy takes a moment to be enforced: wait until the person without the level is refused (or a while, when no credential carries a mark)
for _ in $(seq 40); do
  as "$W/c-person" delete ns victim --dry-run=server > "$W/out" 2>&1; grep -q 'krateo:step-up-required' "$W/out" && break
  [ "$EXPECT_HUMAN_MARK" = 1 ] || { sleep 10; break; }
  sleep 3
done
for c in $CREDS; do
  as_has "$c" "$LOA" && lvl=yes || lvl=no
  if as_has "$c" "$HUMAN" || as_has "$c" "$DELEG"; then prot=yes; else prot=no; fi
  run_all "$c" "$prot" "$lvl"
done
scn "$GC_LABEL: $bad failure(s)"
[ "$bad" = 0 ]
