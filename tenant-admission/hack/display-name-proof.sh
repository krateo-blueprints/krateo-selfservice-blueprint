#!/usr/bin/env bash
# Prove, against a real kube-apiserver (>= 1.30), the policy on the VALUE of krateo.io/display-name on a Namespace
# (tenant-admission/templates/display-name.yaml), and who may write it. helm-unittest cannot run CEL, so this is the policy-level test.
#
#   tenant-admission/hack/display-name-proof.sh --kubeconfig <file> [--context <ctx>]
#
# Disposable cluster only (a kind cluster): it applies the policy itself, from this checkout, and creates throwaway namespaces.
# It never reads a Secret. Checks:
#   - good names are admitted (a plain one, one letter, Unicode letters, & ' ( ) / - and a dot, exactly 64 characters);
#   - bad names are refused with the message (empty, 65 characters, leading or trailing space, trailing dash, < >, a newline, a tab);
#   - the refusal also holds on an UPDATE of an existing Namespace, and a Namespace WITHOUT the annotation is never touched;
#   - an older bad value that predates the policy does not make the Namespace un-updatable (a label change passes), while changing
#     it to another bad value is refused;
#   - WHO may write: a user with the `admin` ClusterRole bound by a RoleBinding in a tenant namespace (what a tenant is) cannot patch
#     the Namespace, and a cluster administrator can (a SubjectAccessReview through `kubectl auth can-i`, one resource, no --list).
set -euo pipefail
KUBECONFIG_PATH=""; CTX=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig) KUBECONFIG_PATH="${2:-}"; shift 2 ;;
    --context) CTX="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$KUBECONFIG_PATH" ] || { echo "--kubeconfig is required" >&2; exit 2; }
export KUBECONFIG="$KUBECONFIG_PATH"
[ "$(kubectl config get-contexts -o name | wc -l | tr -d ' ')" = "1" ] || { echo "the kubeconfig must hold exactly one context" >&2; exit 1; }
K=(kubectl --request-timeout=60s); [ -z "$CTX" ] || K+=(--context "$CTX")
case "$("${K[@]}" config current-context)" in kind-*) ;; *) echo "refusing: not a kind cluster" >&2; exit 2 ;; esac
here="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
fail=0
ok(){ echo "PASS $*"; }
bad(){ echo "FAIL $*"; fail=1; }
NS=(dn-good dn-bad dn-plain dn-legacy dn-who)
cleanup(){ "${K[@]}" delete ns "${NS[@]}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
           "${K[@]}" delete validatingadmissionpolicybinding krateo-namespace-display-name --ignore-not-found >/dev/null 2>&1 || true
           "${K[@]}" delete validatingadmissionpolicy krateo-namespace-display-name --ignore-not-found >/dev/null 2>&1 || true
           rm -rf "$WORK"; }
trap cleanup EXIT

cp -R "$here" "$WORK/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$WORK/chart/Chart.yaml"; rm -f "$WORK/chart/Chart.yaml.bak"
helm template tenant-admission "$WORK/chart" -s templates/display-name.yaml > "$WORK/all.yaml"
awk 'BEGIN{n=0} /^---$/{n++; next} {print > ("'"$WORK"'/part" n ".yaml")}' "$WORK/all.yaml"
POLICY="$WORK/part0.yaml"; BINDING="$WORK/part1.yaml"
grep -q "kind: ValidatingAdmissionPolicy$" "$POLICY" && grep -q "kind: ValidatingAdmissionPolicyBinding" "$BINDING" || { echo "unexpected render" >&2; exit 1; }

MSG="krateo.io/display-name must be 1 to 64 characters"
ns_with(){ # name annotation-value  (the value goes through JSON, so a newline or a tab reaches the server as written)
  jq -n --arg n "$1" --arg v "$2" '{apiVersion:"v1",kind:"Namespace",metadata:{name:$n,annotations:{"krateo.io/display-name":$v}}}' | "${K[@]}" create -f - 2>&1
}
# 1. Before the binding exists: a namespace that carries an older, bad value (the policy must not lock it afterwards).
"${K[@]}" apply -f "$POLICY" >/dev/null
out=$(ns_with dn-legacy "bad name -") && ok "no binding yet: the legacy namespace with a bad value is created" || bad "legacy namespace: $out"
"${K[@]}" apply -f "$BINDING" >/dev/null
# the binding is picked up by the apiserver within seconds: wait until a bad value is refused
for _ in $(seq 1 60); do
  o=$(printf '%s' '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"dn-probe","annotations":{"krateo.io/display-name":"<"}}}' | "${K[@]}" create --dry-run=server -f - 2>&1 || true)
  grep -qF "$MSG" <<<"$o" && break; sleep 2
done
grep -qF "$MSG" <<<"$o" && ok "the policy is enforced" || { bad "the policy is not enforced after 120 s: $o"; exit 1; }

# 2. Good names are admitted.
long64=$(printf 'A%.0s' $(seq 1 64))
i=0
for v in "Acme S.p.A." "A" "Società Rossi S.r.l." "O'Brien & Sons (UK)" "Müller/Söhne - Verwaltung" "Café ’80" "$long64"; do
  i=$((i+1)); n="dn-good"; [ "$i" = 1 ] || n="dn-good-$i"; NS+=("$n")
  out=$(ns_with "$n" "$v") && ok "admitted: '${v:0:40}'" || bad "refused: '${v:0:40}': $out"
done
# 3. Bad names are refused with the message.
long65="${long64}A"
bi=0
while IFS= read -r -d '' v; do
  bi=$((bi+1))
  out=$(ns_with dn-bad "$v" || true)
  if grep -qF "$MSG" <<<"$out"; then ok "refused: bad value #$bi"; else bad "bad value #$bi was not refused: $out"; "${K[@]}" delete ns dn-bad --ignore-not-found >/dev/null 2>&1 || true; fi
done < <(printf '%s\0' "" "$long65" " Acme" "Acme " "Acme -" "<b>Acme</b>" $'Acme\nCorp' $'Acme\tCorp' "-Acme" "Acme & ")

# 4. UPDATE: a bad value on an existing namespace is refused, a good one admitted, a namespace without the annotation is untouched.
"${K[@]}" create ns dn-plain >/dev/null
out=$("${K[@]}" annotate ns dn-plain krateo.io/display-name="<script>" 2>&1 || true)
grep -qF "$MSG" <<<"$out" && ok "UPDATE with a bad value refused" || bad "UPDATE bad: $out"
out=$("${K[@]}" annotate ns dn-plain krateo.io/display-name="Acme S.p.A." 2>&1) && ok "UPDATE with a good value admitted" || bad "UPDATE good: $out"
out=$("${K[@]}" label ns dn-plain touched=1 2>&1) && ok "an unrelated update of a namespace with a good name is admitted" || bad "label update: $out"
"${K[@]}" create ns dn-who >/dev/null
out=$("${K[@]}" label ns dn-who touched=1 2>&1) && ok "a namespace without the annotation is untouched by the policy" || bad "no-annotation namespace: $out"

# 5. The legacy value: a label change passes (the value did not change), another bad value is refused, a good one is admitted.
out=$("${K[@]}" label ns dn-legacy touched=1 2>&1) && ok "legacy bad value: an unrelated update still passes" || bad "legacy label update: $out"
out=$("${K[@]}" annotate ns dn-legacy --overwrite krateo.io/display-name="still bad -" 2>&1 || true)
grep -qF "$MSG" <<<"$out" && ok "legacy: changing it to another bad value is refused" || bad "legacy change: $out"
out=$("${K[@]}" annotate ns dn-legacy --overwrite krateo.io/display-name="Fixed Name" 2>&1) && ok "legacy: fixing it is admitted" || bad "legacy fix: $out"

# 6. WHO: a tenant (the admin ClusterRole bound by a RoleBinding in its own namespace) cannot patch the Namespace; a cluster administrator can.
"${K[@]}" create rolebinding dn-tenant -n dn-who --clusterrole=admin --user=dn-tenant >/dev/null
can(){ "${K[@]}" auth can-i "$@" 2>/dev/null || true; }
[ "$(can patch namespace/dn-who --as dn-tenant)" = no ] && ok "SubjectAccessReview: a tenant user cannot patch its own Namespace" || bad "a tenant user can patch a Namespace"
[ "$(can patch namespace/dn-who --as dn-tenant -n dn-who)" = no ] && ok "same with the namespace given" || bad "tenant can patch (-n)"
[ "$(can update namespace/dn-who --as dn-tenant)" = no ] && ok "a tenant user cannot update it either" || bad "tenant can update"
[ "$(can create rolebindings -n dn-who --as dn-tenant)" = yes ] && ok "control: the same tenant user can act inside its namespace (the RoleBinding works)" || bad "control: the tenant RoleBinding grants nothing"
[ "$(can patch namespace/dn-who --as dn-admin --as-group system:masters)" = yes ] && ok "control: a cluster administrator can patch the Namespace" || bad "control: the administrator cannot patch"

echo; [ "$fail" = 0 ] && echo "ALL PASSED" || echo "FAILED"
exit "$fail"
