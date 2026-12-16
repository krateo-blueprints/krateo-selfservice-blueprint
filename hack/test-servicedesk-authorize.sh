#!/usr/bin/env bash
# Test of hack/servicedesk-authorize.sh against a fake Zendesk (a local HTTP stub) and a throw-away
# kind cluster standing in for the tenant's child. The cluster is created and deleted by this script.
#
# Proves: the Secret has the keys token and refresh_token and the label external-secrets.io/type=webhook;
# the PKCE exchange really verifies the verifier; nothing secret reaches stdout, stderr or any process
# argument list (a sampler records every process's command line during every run); an agent, admin, wrong-organization or
# undeterminable-identity token aborts and writes nothing (the identity is read from /users/me, mandatory);
# an OAuth client without users:read is reported as such (invalid_scope); the context and server are
# printed and confirmed before the browser step; an existing Secret is refused without --replace and overwritten with it;
# a missing child namespace is refused; paste mode works.
# Needs kind, kubectl, jq, curl, openssl, python3. Every token here is a placeholder.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/servicedesk-authorize.sh"
cluster="sd-authz-$$"
work="$(mktemp -d)"
export KUBECONFIG="$work/kubeconfig"
ctx="kind-$cluster"
stub_pid=""; sampler_pid=""
cleanup() {
	[ -z "$sampler_pid" ] || kill "$sampler_pid" 2>/dev/null || true
	[ -z "$stub_pid" ] || kill "$stub_pid" 2>/dev/null || true
	kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "ok   $*"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got '$2', want '$3'"; fi; }

kind create cluster --name "$cluster" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 120s >/dev/null 2>&1 || fail "kind create cluster"
for ns in zendesk-acme zendesk-globex zendesk-agentco zendesk-pasteco zendesk-wrongorg zendesk-undet zendesk-endpoint zendesk-reqorg zendesk-scopeex zendesk-scopeau zendesk-custom zendesk-confirm; do
	kubectl --context "$ctx" create namespace "$ns" >/dev/null
done

setcfg() { jq -n --arg r "$1" --arg o "$2" --arg m "$3" --arg a "${4:-requests:read requests:write users:read}" '{role:$r, org:$o, orgmode:$m, allowed_scopes:$a}' >"$work/cfg"; }
setcfg end-user acme sideload
STUB_CFG_FILE="$work/cfg" STUB_VERIFIER_FILE="$work/verifiers" python3 -I "$here/servicedesk-authorize-test/zendesk_stub.py" "$work/port" &
stub_pid=$!
for _ in $(seq 1 50); do [ -s "$work/port" ] && break; sleep 0.1; done
[ -s "$work/port" ] || fail "stub did not start"
base="http://127.0.0.1:$(cat "$work/port")"

# Sampler: every process's full command line, 20 times a second, for the whole test.
( while :; do ps -axww -o args= >>"$work/argv.log" 2>/dev/null; sleep 0.05; done ) &
sampler_pid=$!
# Planted control: a process whose argument the sampler must see, so a clean grep below means something.
bash -c 'sleep 2; :' CANARY-ARGV-PLANT &  # the trailing ':' stops bash exec-ing sleep and dropping the argument

redirect_port=18765
# "Browser": reads the authorize URL the script printed, registers the approval with the stub,
# then follows the redirect like the browser would. $1 = output file, $2 = code, $3 = mode (redirect|print)
approve() {
	local out="$1" code="$2" url
	for _ in $(seq 1 100); do url="$(grep -o 'http://127[^ ]*oauth/authorizations/new?[^ ]*' "$out" 2>/dev/null | head -1 || true)"; [ -n "$url" ] && break; sleep 0.1; done
	[ -n "$url" ] || fail "no authorize URL printed"
	local q="${url#*\?}" challenge state
	challenge="$(tr '&' '\n' <<<"$q" | sed -n 's/^code_challenge=//p')"
	state="$(tr '&' '\n' <<<"$q" | sed -n 's/^state=//p')"
	grep -q 'client_id=krateo-acme-public' <<<"$q" || fail "client_id missing from authorize URL"
	grep -q 'code_challenge_method=S256' <<<"$q" || fail "PKCE method missing"
	jq -n --arg c "$challenge" --arg k "$code" '{challenge:$c, code:$k}' | curl -sS -X POST "$base/_register" --data-binary @- >/dev/null
	APPROVED_STATE="$state"
}
follow() { # code, state: what the browser does after the user approves
	for _ in $(seq 1 50); do
		curl -sS -o /dev/null "http://127.0.0.1:$redirect_port/callback?code=$1&state=$2" 2>/dev/null && return 0
		sleep 0.1
	done
	fail "redirect listener not reachable"
}
run() { # name, then script args; stdout+stderr in $work/<name>.out, exit code in $work/<name>.rc
	local name="$1"; shift
	set +e
	"$script" "$@" >"$work/$name.out" 2>&1 </dev/null
	echo $? >"$work/$name.rc"
	set -e
}
secret_field() { kubectl --context "$ctx" -n "$1" get secret zendesk-request-token -o "jsonpath={.data.$2}" | base64 -d; }

common=(--client-id krateo-acme-public --child-context "$ctx" --yes --zendesk-url "$base" --redirect-port "$redirect_port" --timeout 20 --organization acme)

# --- 1. happy path: end-user token, listener mode
( run happy --instance acme "${common[@]}" ) &
happy_pid=$!
approve "$work/happy.out" CODE-HAPPY
follow CODE-HAPPY "$APPROVED_STATE"
wait "$happy_pid"
check "happy path exits 0" "$(cat "$work/happy.rc")" 0
grep -q 'requester role: end-user; organization: acme' "$work/happy.out" || fail "role and organization not reported"
ok "role and organization name reported"
grep -q 'granted: access token 172800 s, refresh token 2592000 s' "$work/happy.out" || fail "lifetimes not requested"
ok "lifetimes 172800 / 2592000 granted"
check "Secret key names" "$(kubectl --context "$ctx" -n zendesk-acme get secret zendesk-request-token -o json | jq -r '[.data|keys[]]|sort|join(",")')" "refresh_token,token"
check "ESO label" "$(kubectl --context "$ctx" -n zendesk-acme get secret zendesk-request-token -o jsonpath='{.metadata.labels.external-secrets\.io/type}')" webhook
check "token value stored" "$(secret_field zendesk-acme token)" FAKE-ACCESS-TOKEN-1-7f3c9a1e
check "refresh value stored" "$(secret_field zendesk-acme refresh_token)" FAKE-REFRESH-TOKEN-1-b81d44c2
grep -q 'kubectl --context kind-.* get zendeskrequests -A' "$work/happy.out" || fail "next steps missing"
ok "next steps printed"

# --- 2. a second run without --replace is refused before any browser step
run norepl --instance acme "${common[@]}"
check "existing Secret refused (exit)" "$(cat "$work/norepl.rc")" 1
grep -q 'already exists' "$work/norepl.out" || fail "refusal message missing"
grep -q 'oauth/authorizations/new' "$work/norepl.out" && fail "refusal came after the authorize step"
check "old token untouched" "$(secret_field zendesk-acme token)" FAKE-ACCESS-TOKEN-1-7f3c9a1e

# --- 3. --replace overwrites
( run repl --instance acme --replace "${common[@]}" ) &
repl_pid=$!
approve "$work/repl.out" CODE-REPL
follow CODE-REPL "$APPROVED_STATE"
wait "$repl_pid"
check "--replace exits 0" "$(cat "$work/repl.rc")" 0
check "--replace new token" "$(secret_field zendesk-acme token)" FAKE-ACCESS-TOKEN-2-7f3c9a1e
check "--replace keeps the label" "$(kubectl --context "$ctx" -n zendesk-acme get secret zendesk-request-token -o jsonpath='{.metadata.labels.external-secrets\.io/type}')" webhook

# --- 4. agent-role token aborts and writes nothing
setcfg agent acme sideload
( run agent --instance agentco "${common[@]}" ) &
agent_pid=$!
approve "$work/agent.out" CODE-AGENT
follow CODE-AGENT "$APPROVED_STATE"
wait "$agent_pid"
check "agent token aborts (exit)" "$(cat "$work/agent.rc")" 3
grep -q 'ABORT' "$work/agent.out" || fail "abort message missing"
grep -q 'Revoke' "$work/agent.out" || fail "revoke guidance missing"
if kubectl --context "$ctx" -n zendesk-agentco get secret zendesk-request-token >/dev/null 2>&1; then fail "a Secret was written for an agent token"; fi
ok "no Secret written for the agent token"
setcfg admin acme sideload
( run admin --instance agentco "${common[@]}" ) &
admin_pid=$!
approve "$work/admin.out" CODE-ADMIN
follow CODE-ADMIN "$APPROVED_STATE"
wait "$admin_pid"
check "admin token aborts (exit)" "$(cat "$work/admin.rc")" 3
setcfg end-user acme sideload

# --- 5. a wrong state is refused, nothing written
( run badstate --instance globex "${common[@]}" ) &
bs_pid=$!
approve "$work/badstate.out" CODE-BADSTATE
follow CODE-BADSTATE wrong-state
wait "$bs_pid"
check "state mismatch refused" "$(cat "$work/badstate.rc")" 1
if kubectl --context "$ctx" -n zendesk-globex get secret zendesk-request-token >/dev/null 2>&1; then fail "a Secret was written after a state mismatch"; fi
ok "no Secret after a state mismatch"

# --- 6. paste mode (address pasted on stdin)
# a fifo keeps the script's stdin open until the address is pasted
mkfifo "$work/paste.in"
( set +e
  "$script" --instance pasteco --paste "${common[@]}" >"$work/paste.out" 2>&1 <"$work/paste.in"
  echo $? >"$work/paste.rc" ) &
paste_pid=$!
exec 7>"$work/paste.in"
approve "$work/paste.out" CODE-PASTE
printf 'http://127.0.0.1:%s/callback?code=CODE-PASTE&state=%s\n' "$redirect_port" "$APPROVED_STATE" >&7
exec 7>&-
wait "$paste_pid"
check "paste mode exits 0" "$(cat "$work/paste.rc")" 0
check "paste mode Secret keys" "$(kubectl --context "$ctx" -n zendesk-pasteco get secret zendesk-request-token -o json | jq -r '[.data|keys[]]|sort|join(",")')" "refresh_token,token"

# --- 7. the organization and identity are mandatory
# An end user with no request yet passes (the identity comes from /users/me, not from a request).
grep -q 'requester role: end-user; organization: acme' "$work/happy.out" || fail "end user without requests did not pass"
ok "end user with no request passes"
browse() { # name, instance, code, extra args...: run, approve, follow; expects the script to run in background
	local name="$1" inst="$2" code="$3"; shift 3
	( run "$name" --instance "$inst" "$@" ) &
	local bp=$!
	approve "$work/$name.out" "$code"
	follow "$code" "$APPROVED_STATE"
	wait "$bp"
}
setcfg end-user other sideload
browse wrongorg wrongorg CODE-WO "${common[@]}"
check "wrong organization aborts (exit)" "$(cat "$work/wrongorg.rc")" 3
grep -q "expected 'acme'" "$work/wrongorg.out" || fail "wrong-organization message missing"
if kubectl --context "$ctx" -n zendesk-wrongorg get secret zendesk-request-token >/dev/null 2>&1; then fail "a Secret was written for the wrong organization"; fi
ok "no Secret for the wrong organization"
browse custom custom CODE-CU "${common[@]}" --organization other
check "--organization other passes for org other" "$(cat "$work/custom.rc")" 0
setcfg end-user acme noorg
browse noorg undet CODE-NO "${common[@]}"
check "user without an organization aborts" "$(cat "$work/noorg.rc")" 3
setcfg end-user acme none
browse undet undet CODE-UN "${common[@]}" --organization acme
check "undeterminable organization aborts (exit)" "$(cat "$work/undet.rc")" 2
if kubectl --context "$ctx" -n zendesk-undet get secret zendesk-request-token >/dev/null 2>&1; then fail "a Secret was written though the organization was undeterminable"; fi
ok "no Secret when the organization cannot be determined"
setcfg end-user acme endpoint
browse endpoint endpoint CODE-EP "${common[@]}" --organization acme
check "organization via /organizations/<id> passes" "$(cat "$work/endpoint.rc")" 0
setcfg end-user acme requests
browse reqorg reqorg CODE-RQ "${common[@]}" --organization acme
check "organization via requests sideload passes" "$(cat "$work/reqorg.rc")" 0
# users:read not allowed on the client: refused at the token exchange, with the precondition named
setcfg end-user acme sideload "requests:read requests:write"
browse scopeex scopeex CODE-SX "${common[@]}" --organization acme
check "invalid_scope at exchange aborts (exit)" "$(cat "$work/scopeex.rc")" 1
grep -q 'Add users:read to the client' "$work/scopeex.out" || fail "scope precondition message missing"
if kubectl --context "$ctx" -n zendesk-scopeex get secret zendesk-request-token >/dev/null 2>&1; then fail "a Secret was written after invalid_scope"; fi
ok "invalid_scope at exchange names the precondition, nothing written"
# invalid_scope at the authorize redirect
setcfg end-user acme sideload
( run scopeau --instance scopeau "${common[@]}" ) &
sa_pid=$!
approve "$work/scopeau.out" CODE-SA
follow "CODE-SA&error=invalid_scope" "$APPROVED_STATE"
wait "$sa_pid"
check "invalid_scope at authorize aborts (exit)" "$(cat "$work/scopeau.rc")" 1
grep -q 'Add users:read to the client' "$work/scopeau.out" || fail "scope precondition message missing at authorize"
ok "invalid_scope at authorize names the precondition"

# --- 7b. confirmation before the write; default context from the KUBECONFIG
printf 'n\n' >"$work/answer"
set +e
CONFIRM_FROM="$work/answer" "$script" --instance confirm --client-id krateo-acme-public --zendesk-url "$base" --redirect-port "$redirect_port" --timeout 5 >"$work/confirm.out" 2>&1 </dev/null
echo $? >"$work/confirm.rc"
set -e
check "answering n refuses" "$(cat "$work/confirm.rc")" 1
grep -q "About to write Secret zendesk-confirm/zendesk-request-token in kube context '$ctx' (API server https://" "$work/confirm.out" || fail "context and server not printed (default context from KUBECONFIG)"
grep -q 'oauth/authorizations/new' "$work/confirm.out" && fail "the browser step came before the confirmation"
ok "context and server printed, default context taken from KUBECONFIG, n stops before the browser step"
printf 'y\n' >"$work/answer"
( set +e
  CONFIRM_FROM="$work/answer" "$script" --instance confirm --organization acme --client-id krateo-acme-public --zendesk-url "$base" --redirect-port "$redirect_port" --timeout 20 >"$work/confirmy.out" 2>&1 </dev/null
  echo $? >"$work/confirmy.rc" ) &
cy_pid=$!
approve "$work/confirmy.out" CODE-CY
follow CODE-CY "$APPROVED_STATE"
wait "$cy_pid"
check "answering y proceeds and writes" "$(cat "$work/confirmy.rc")" 0

# --- 8. missing namespace / missing context / bad instance
run nons --instance nope "${common[@]}"
check "missing child namespace refused" "$(cat "$work/nons.rc")" 1
grep -q 'namespace zendesk-nope does not exist' "$work/nons.out" || fail "namespace message missing"
run noctx --instance acme --client-id x --child-context does-not-exist --zendesk-url "$base"
check "unknown context refused" "$(cat "$work/noctx.rc")" 1
run badinst --instance 'Bad_Name' "${common[@]}"
check "bad instance refused" "$(cat "$work/badinst.rc")" 1
run realhttp --instance acme --client-id x --child-context "$ctx" --zendesk-url http://example.com
check "plain-http Zendesk URL refused" "$(cat "$work/realhttp.rc")" 1

# --- 9. --verify-only
run vonly --instance acme --child-context "$ctx" --verify-only
check "--verify-only exits 0" "$(cat "$work/vonly.rc")" 0
kubectl --context "$ctx" -n zendesk-acme patch secret zendesk-request-token --type=json -p '[{"op":"remove","path":"/data/refresh_token"}]' >/dev/null
run vbad --instance acme --child-context "$ctx" --verify-only
check "--verify-only catches a missing key" "$(cat "$work/vbad.rc")" 1

# --- 10. nothing secret in any output or in any process argument list
kill "$sampler_pid" 2>/dev/null || true; sampler_pid=""
samples="$(wc -l <"$work/argv.log")"
[ "$samples" -gt 1000 ] || fail "sampler recorded only $samples process lines"
ok "sampler recorded $samples process command lines"
grep -q 'servicedesk-authorize' "$work/argv.log" || fail "sampler never saw the script"
grep -q 'kubectl' "$work/argv.log" || fail "sampler never saw kubectl"
grep -q 'CANARY-ARGV-PLANT' "$work/argv.log" || fail "sampler missed the planted canary argument"
ok "sampler saw the script and kubectl"
leak=0
for needle in FAKE-ACCESS-TOKEN FAKE-REFRESH-TOKEN 7f3c9a1e b81d44c2; do
	if grep -q "$needle" "$work/argv.log"; then echo "LEAK of $needle in a process argument list"; leak=1; fi
	if cat "$work"/*.out | grep -q "$needle"; then echo "LEAK of $needle in stdout/stderr"; leak=1; fi
done
# The PKCE verifier is secret too: the stub recorded every one it received.
[ "$(wc -l <"$work/verifiers")" -ge 5 ] || fail "stub recorded too few verifiers"
while IFS= read -r v; do
	[ -n "$v" ] || continue
	if grep -qF -- "$v" "$work/argv.log"; then echo "LEAK of a PKCE verifier in a process argument list"; leak=1; fi
	if cat "$work"/*.out | grep -qF -- "$v"; then echo "LEAK of a PKCE verifier in stdout/stderr"; leak=1; fi
done <"$work/verifiers"
[ "$leak" = 0 ] || fail "secret material leaked"
ok "no token in stdout, stderr or any process argument list"
echo "PASS"
