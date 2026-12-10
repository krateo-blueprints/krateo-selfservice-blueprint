#!/usr/bin/env bash
# servicedesk-authorize.sh - authorize a tenant's child service desk, ONCE per tenant.
#
# Runs the OAuth authorization-code grant with PKCE on the tenant's PUBLIC OAuth client (no client
# secret), signed in to Zendesk as the tenant's support-contact END USER, and writes the resulting
# token pair into the Secret the child's zendesk-organisations rotation reads:
#
#   namespace  zendesk-<instance>              (in the CHILD; the child installer creates it once
#                                               childKrateo.serviceDesk.enabled is on)
#   name       zendesk-request-token
#   keys       token, refresh_token
#   label      external-secrets.io/type=webhook (External Secrets Operator ignores the Secret without it)
#
# Usage (the child's kubeconfig is created for this one command and removed by vcluster; it is
# never left on disk):
#   vcluster connect <instance> -n <namespace of the child> -- \
#       hack/servicedesk-authorize.sh --instance <name> --client-id <public OAuth client id> [options]
# or, with a context you already have for the child:
#   hack/servicedesk-authorize.sh --instance <name> --client-id <id> --child-context <ctx> [options]
#
# Precondition on the OAuth client: Allowed scopes must include requests:read, requests:write AND
# users:read (the script reads GET /api/v2/users/me to prove the token is an end user's), and the
# redirect URLs must include http://127.0.0.1:<redirect port>/callback (default port 8765). Without
# users:read Zendesk answers invalid_scope and the script stops, naming this precondition.
#
# Required
#   --instance <name>        the tenant instance (acme); the namespace is zendesk-<name>
#   --client-id <id>         the public OAuth client's identifier (not a secret); the same value as
#                            childKrateo.serviceDesk.oauthClientId on the tenant's CR
# Options
#   --child-context <ctx>    the kube context of the tenant's CHILD. Default: the current context of
#                            the KUBECONFIG the script gets (what `vcluster connect ... -- <command>`
#                            provides). The script never fetches or writes a kubeconfig. It prints the
#                            context and the API server it will write to and asks y/N first.
#   --yes                    skip that confirmation
#   --organization <name>    the Zendesk organization the support contact must belong to; default is
#                            the instance name
#   --replace                overwrite a Secret that already exists (without it an existing Secret
#                            is refused)
#   --paste                  do not open a listener: after approving, copy the address the browser
#                            lands on (http://127.0.0.1:.../callback?code=...) or just the code, and
#                            paste it when asked. For when the browser is on another machine.
#   --zendesk-url <url>      default https://krateo.zendesk.com (http is accepted only for 127.0.0.1)
#   --redirect-port <port>   default 8765
#   --timeout <seconds>      how long to wait for the redirect, default 300
#   --verify-only            do not authorize: only check the Secret's shape and label in the child
#   -h, --help
#
# Who runs it: a platform operator, once per tenant, with a browser signed in to Zendesk as the tenant's
# support-contact END USER. Never sign in as an agent or admin: with the token, the script reads
# GET /api/v2/users/me and refuses, writing nothing, unless the role is end-user AND the user's
# organization is the expected one. If that cannot be determined it refuses too.
#
# What it never does: print a token, write one to disk, or pass one in an argument list. The token
# response lives in one shell variable and reaches jq, curl and kubectl through pipes. It reads no
# Secret value. It touches only the one context you name, and only the Secret in zendesk-<instance>.
set -euo pipefail
set +x
umask 077
[[ $- != *x* ]] || { echo "error: refusing to run under xtrace: it would print the tokens" >&2; exit 1; }

die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

INSTANCE=""; CLIENT_ID=""; CTX=""; ORG=""; YES=0; REPLACE=0; PASTE=0; VERIFY_ONLY=0
BASE="https://krateo.zendesk.com"; PORT=8765; TIMEOUT=300
SECRET_NAME="zendesk-request-token"
SCOPE="requests:read requests:write users:read"
# What the rotation contract asks for: 48 h access tokens, 30 day refresh tokens.
EXPIRES_IN=172800; REFRESH_EXPIRES_IN=2592000

while [ $# -gt 0 ]; do
	case "$1" in
	--instance) INSTANCE="${2:-}"; shift 2 ;;
	--client-id) CLIENT_ID="${2:-}"; shift 2 ;;
	--child-context) CTX="${2:-}"; shift 2 ;;
	--organization) ORG="${2:-}"; shift 2 ;;
	--yes) YES=1; shift ;;
	--replace) REPLACE=1; shift ;;
	--paste) PASTE=1; shift ;;
	--zendesk-url) BASE="${2:-}"; shift 2 ;;
	--redirect-port) PORT="${2:-}"; shift 2 ;;
	--timeout) TIMEOUT="${2:-}"; shift 2 ;;
	--verify-only) VERIFY_ONLY=1; shift ;;
	-h|--help) usage; exit 0 ;;
	*) usage >&2; die "unknown argument: $1" ;;
	esac
done
BASE="${BASE%/}"

[ -n "$INSTANCE" ] || die "--instance is required"
[ "$VERIFY_ONLY" = 1 ] || [ -n "$CLIENT_ID" ] || die "--client-id is required"
[[ "$INSTANCE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "--instance must be a DNS label"
NS="zendesk-${INSTANCE}"
ORG="${ORG:-$INSTANCE}"
[ "${#NS}" -le 63 ] || die "namespace $NS is longer than 63 characters"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "--redirect-port must be an integer"
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die "--timeout must be an integer"
case "$BASE" in
https://*) ;;
http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*) ;;
*) die "--zendesk-url must be https (http only for 127.0.0.1)" ;;
esac
REDIRECT_URI="http://127.0.0.1:${PORT}/callback"

if [ -z "$CTX" ]; then
	command -v kubectl >/dev/null || die "kubectl not found"
	CTX="$(kubectl config current-context 2>/dev/null)" || CTX=""
	[ -n "$CTX" ] || die "no --child-context and the KUBECONFIG has no current context. Run this through: vcluster connect <instance> -n <namespace of the child> -- hack/servicedesk-authorize.sh ..."
fi
kc() { kubectl --context "$CTX" "$@"; }
SCOPE_HELP="the OAuth client refused the scope. Add users:read to the client's Allowed scopes (it must allow requests:read, requests:write and users:read), then rerun."

# ---------------------------------------------------------------- 2. preflight, read-only
for t in jq curl openssl kubectl; do command -v "$t" >/dev/null || die "$t not found"; done
[ "$PASTE" = 1 ] || command -v python3 >/dev/null || die "python3 not found (needed for the redirect listener; use --paste without it)"

kubectl config get-contexts -o name 2>/dev/null | grep -Fxq -- "$CTX" || die "kube context '$CTX' does not exist"

if ! kc get namespace "$NS" -o name >/dev/null 2>&1; then
	die "namespace $NS does not exist in context '$CTX'. Is that the tenant's CHILD, and is childKrateo.serviceDesk.enabled on? The child installer creates the namespace; wait for it, then rerun."
fi

secret_exists=0
if kc -n "$NS" get secret "$SECRET_NAME" -o name >/dev/null 2>&1; then secret_exists=1; fi

# ---------------------------------------------------------------- verification helpers
# Checks the shape of the Secret without reading a value: names of the keys and the label only.
verify_secret_shape() {
	local keys label
	keys="$(kc -n "$NS" get secret "$SECRET_NAME" -o json | jq -r '[.data // {} | keys[]] | sort | join(",")')" || return 1
	label="$(kc -n "$NS" get secret "$SECRET_NAME" -o json | jq -r '.metadata.labels["external-secrets.io/type"] // ""')" || return 1
	[ "$keys" = "refresh_token,token" ] || { echo "FAIL: Secret keys are '$keys', want refresh_token,token" >&2; return 1; }
	[ "$label" = "webhook" ] || { echo "FAIL: Secret label external-secrets.io/type is '$label', want webhook" >&2; return 1; }
	echo "ok: Secret $NS/$SECRET_NAME has keys token, refresh_token and label external-secrets.io/type=webhook"
}

# GET $1 (a path) with the token in $2 (a shell variable, passed to curl through stdin); prints the
# body, returns 0 only on HTTP 200.
zd_get() {
	local out status
	out="$(printf 'header = "Authorization: Bearer %s"\n' "$2" |
		curl -sS -K - -o /dev/stdout -w '\n%{http_code}' "$BASE$1" 2>/dev/null)" || return 2
	status="${out##*$'\n'}"
	[ "$status" = 200 ] || return 1
	printf '%s' "${out%$'\n'*}"
}

# Mandatory identity check on the token's own user. Returns 0 only when the role is end-user AND the
# user's organization is $ORG; 3 for a wrong role or organization; 2 when it cannot be determined.
# Role and organization_id come from GET /api/v2/users/me (users:read). The organization name comes
# from that call's organizations sideload, else GET /api/v2/organizations/<id>, else the organizations
# sideload of the requests list.
check_identity() {
	local tok="$1" me role oid oname body
	me="$(zd_get '/api/v2/users/me.json?include=organizations' "$tok")" || {
		echo "REFUSE: GET /api/v2/users/me failed with the token (is users:read granted?); the user's role cannot be determined." >&2; return 2; }
	role="$(printf '%s' "$me" | jq -r '.user.role // ""' 2>/dev/null)"
	oid="$(printf '%s' "$me" | jq -r '.user.organization_id // ""' 2>/dev/null)"
	if [ "$role" != end-user ]; then
		echo "requester role: ${role:-unknown}" >&2; return 3
	fi
	[ -n "$oid" ] || { echo "REFUSE: the user has no organization; expected '$ORG'." >&2; return 3; }
	oname="$(printf '%s' "$me" | jq -r --argjson id "$oid" '(.organizations // []) | map(select(.id == $id)) | .[0].name // ""' 2>/dev/null)"
	if [ -z "$oname" ]; then
		body="$(zd_get "/api/v2/organizations/${oid}.json" "$tok")" && oname="$(printf '%s' "$body" | jq -r '.organization.name // ""' 2>/dev/null)"
	fi
	if [ -z "$oname" ]; then
		body="$(zd_get '/api/v2/requests.json?include=organizations' "$tok")" && oname="$(printf '%s' "$body" | jq -r --argjson id "$oid" '(.organizations // []) | map(select(.id == $id)) | .[0].name // ""' 2>/dev/null)"
	fi
	[ -n "$oname" ] || { echo "REFUSE: the user's organization (id $oid) cannot be resolved to a name, so it cannot be compared with '$ORG'." >&2; return 2; }
	echo "requester role: end-user; organization: $oname"
	[ "$oname" = "$ORG" ] || { echo "REFUSE: organization is '$oname', expected '$ORG' (--organization)." >&2; return 3; }
	return 0
}

if [ "$VERIFY_ONLY" = 1 ]; then
	[ "$secret_exists" = 1 ] || die "Secret $NS/$SECRET_NAME does not exist in '$CTX'"
	verify_secret_shape
	exit $?
fi

if [ "$secret_exists" = 1 ] && [ "$REPLACE" != 1 ]; then
	die "Secret $NS/$SECRET_NAME already exists in '$CTX'. Rerun with --replace to overwrite it (the old token pair is lost)."
fi
kc -n "$NS" auth can-i create secrets >/dev/null 2>&1 || die "this context may not create Secrets in $NS"

# Say where the Secret will go, and ask, before any browser step.
server="$(kubectl config view --minify --context "$CTX" -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null || true)"
echo "About to write Secret $NS/$SECRET_NAME in kube context '$CTX' (API server ${server:-unknown})."
if [ "$YES" != 1 ]; then
	# CONFIRM_FROM is for the self-test only; a person answers on the terminal.
	IFS= read -r -p "Is that the tenant's child? Continue? [y/N] " answer <"${CONFIRM_FROM:-/dev/tty}" || die "no confirmation (use --yes to skip)"
	case "$answer" in y|Y|yes|YES) ;; *) die "not confirmed; nothing was written" ;; esac
fi

# ---------------------------------------------------------------- 3. authorization-code + PKCE
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# One-shot loopback listener: waits for GET /callback, checks state, prints the code on stdout.
LISTENER='
import sys, http.server, urllib.parse, threading, os
port, state, timeout = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
result = {}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path != "/callback":
            self.send_response(404); self.end_headers(); return
        q = urllib.parse.parse_qs(u.query)
        if q.get("state", [""])[0] != state:
            result["err"] = "state mismatch"
        elif "error" in q:
            result["err"] = "authorization refused: " + q["error"][0]
            result["scope"] = q["error"][0] == "invalid_scope"
        elif not q.get("code", [""])[0]:
            result["err"] = "no code in callback"
        else:
            result["code"] = q["code"][0]
        ok = "code" in result
        self.send_response(200); self.send_header("Content-Type", "text/plain"); self.end_headers()
        self.wfile.write(b"Done - you can close this tab." if ok else b"Authorization failed - see the terminal.")
        threading.Thread(target=srv.shutdown, daemon=True).start()
srv = http.server.HTTPServer(("127.0.0.1", port), H)
threading.Timer(timeout, srv.shutdown).start()
srv.serve_forever()
if "code" not in result:
    sys.stderr.write("listener: " + result.get("err", "timed out waiting for the redirect") + "\n")
    sys.stderr.flush()
    os._exit(4 if result.get("scope") else 1)
sys.stdout.write(result["code"])
sys.stdout.flush()
os._exit(0)
'

verifier="$(openssl rand 48 | b64url)"
challenge="$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | b64url)"
state="$(openssl rand 16 | b64url)"
url="$(jq -rn --arg b "$BASE" --arg c "$CLIENT_ID" --arg r "$REDIRECT_URI" --arg s "$SCOPE" \
	--arg ch "$challenge" --arg st "$state" \
	'"\($b)/oauth/authorizations/new?response_type=code&client_id=\($c|@uri)&redirect_uri=\($r|@uri)&scope=\($s|@uri)&code_challenge=\($ch)&code_challenge_method=S256&state=\($st)"')"

echo "Open this URL in a browser signed in to Zendesk as the tenant's support-contact END USER"
echo "(never as an agent or admin) and approve:"
echo "  $url"
code=""
if [ "$PASTE" = 1 ]; then
	echo "After approving the browser lands on ${REDIRECT_URI}?code=... (the page will not load)."
	echo "Copy the whole address, or just the code, and paste it here."
	IFS= read -r -s -p "address or code: " pasted || die "no input"
	echo >&2
	[[ "$pasted" != *error=invalid_scope* ]] || die "$SCOPE_HELP"
	if [[ "$pasted" == *code=* ]]; then
		q="${pasted#*\?}"
		pstate=""; pcode=""
		IFS='&' read -r -a parts <<<"$q"
		for kv in "${parts[@]}"; do
			case "$kv" in
			code=*) pcode="${kv#code=}" ;;
			state=*) pstate="${kv#state=}" ;;
			esac
		done
		[ "$pstate" = "$state" ] || die "the pasted address has a different state than this run: use the address from the URL printed above"
		code="$pcode"
	else
		code="$pasted"
	fi
	unset pasted q pcode
else
	echo "Waiting up to ${TIMEOUT}s for the redirect to ${REDIRECT_URI} ..."
	# state is a CSRF nonce, not a credential, so it may travel in argv.
	lrc=0
code="$(python3 -I -c "$LISTENER" "$PORT" "$state" "$TIMEOUT")" || lrc=$?
	[ "$lrc" != 4 ] || die "$SCOPE_HELP"
	[ "$lrc" = 0 ] || die "no authorization code received"
fi
[ -n "$code" ] || die "empty authorization code"

# Exchange. The request body (code, verifier) goes through stdin; the response is held in a variable.
out="$(printf '%s\n%s\n' "$code" "$verifier" | jq -R -s \
	--arg c "$CLIENT_ID" --arg r "$REDIRECT_URI" --arg s "$SCOPE" \
	--argjson e "$EXPIRES_IN" --argjson re "$REFRESH_EXPIRES_IN" \
	'split("\n") | {grant_type: "authorization_code", code: .[0], code_verifier: .[1],
	  client_id: $c, redirect_uri: $r, scope: $s, expires_in: $e, refresh_token_expires_in: $re}' |
	curl -sS -o /dev/stdout -w '\n%{http_code}' -X POST "$BASE/oauth/tokens" \
		-H 'Content-Type: application/json' --data-binary @- 2>/dev/null)" || die "the token endpoint is unreachable"
unset code verifier
status="${out##*$'\n'}"; RESP="${out%$'\n'*}"; unset out
if [ "$status" != 200 ]; then
	err="$(printf '%s' "$RESP" | jq -r '.error // "unknown_error"' 2>/dev/null || echo unknown_error)"
	unset RESP
	[ "$err" != invalid_scope ] || die "$SCOPE_HELP Nothing was written."
	die "the code exchange failed: $err (HTTP $status). Nothing was written."
fi
printf '%s' "$RESP" | jq -e '(.access_token|type)=="string" and (.refresh_token|type)=="string"' >/dev/null 2>&1 ||
	{ unset RESP; die "the token response lacks access_token or refresh_token. Nothing was written."; }
printf '%s' "$RESP" | jq -r '"granted: access token \(.expires_in // "?") s, refresh token \(.refresh_token_expires_in // "?") s"' 2>/dev/null
granted_ok="$(printf '%s' "$RESP" | jq -r --argjson e "$EXPIRES_IN" --argjson re "$REFRESH_EXPIRES_IN" '(.expires_in == $e) and (.refresh_token_expires_in == $re)' 2>/dev/null || echo false)"
[ "$granted_ok" = true ] || echo "warning: Zendesk granted other lifetimes than the rotation contract asks for ($EXPIRES_IN s / $REFRESH_EXPIRES_IN s); the rotation re-requests them at its first refresh."

# ---------------------------------------------------------------- 5a. who does the token belong to
# Mandatory, and checked BEFORE anything is written: a token of another role or organization never
# reaches the child.
tok="$(printf '%s' "$RESP" | jq -r '.access_token' 2>/dev/null)"
rc=0; check_identity "$tok" || rc=$?
unset tok
if [ "$rc" != 0 ]; then
	unset RESP
	cat >&2 <<MSG
ABORT: the token's user is not the tenant's support-contact end user in organization '$ORG', or that
could not be determined. Nothing was written to the child.
Revoke the grant now: in Zendesk Admin Center, Apps and integrations, APIs, Zendesk API, OAuth clients,
open the client and revoke the access tokens it issued (or sign in as that user and revoke the
authorization under their profile's Authorized apps). Then redo this with the browser signed in as
the support-contact END USER only (a private window, not your own admin or agent session).
MSG
	exit "$rc"
fi

# ---------------------------------------------------------------- 4. write the Secret, from the variable, through stdin
if [ "$secret_exists" = 1 ]; then verb=(apply --server-side --force-conflicts --field-manager=servicedesk-authorize); else verb=(create); fi
if ! printf '%s' "$RESP" | jq --arg n "$SECRET_NAME" --arg ns "$NS" '{
		apiVersion: "v1", kind: "Secret", type: "Opaque",
		metadata: {name: $n, namespace: $ns,
			labels: {"app.kubernetes.io/part-of": "zendesk-kog", "external-secrets.io/type": "webhook"}},
		stringData: {token: .access_token, refresh_token: .refresh_token}}' 2>/dev/null |
	kc "${verb[@]}" -f - >/dev/null; then
	unset RESP
	die "writing the Secret failed"
fi
unset RESP
echo "Secret $NS/$SECRET_NAME written in '$CTX'."

# ---------------------------------------------------------------- 5b. verify the shape, without reading a value
verify_secret_shape || exit 1

# ---------------------------------------------------------------- 6. next steps
cat <<EOF

Next:
  The rotation keeps the token valid from here on (it refreshes every 24 hours).
  A ZendeskRequest that was stuck on ObserveFailed (HTTP 401) leaves it within the next reconcile.
  Check:   kubectl --context $CTX get zendeskrequests -A
  File one test request from the child portal's Service desk page and look for it in Zendesk.
EOF
