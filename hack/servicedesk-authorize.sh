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
# Usage
#   hack/servicedesk-authorize.sh --instance <name> --client-id <public OAuth client id> \
#       --child-context <kube context of the tenant's child> [options]
#
# Required
#   --instance <name>        the tenant instance (acme); the namespace is zendesk-<name>
#   --client-id <id>         the public OAuth client's identifier (not a secret); the same value as
#                            childKrateo.serviceDesk.oauthClientId on the tenant's CR
#   --child-context <ctx>    a kube context that points at the tenant's CHILD cluster. This script
#                            never fetches or writes a kubeconfig; get the context yourself, e.g.
#                              vcluster connect <instance> -n <namespace of the child> \
#                                  --update-current=false --kube-config ./<instance>-child.kubeconfig
#                              export KUBECONFIG=./<instance>-child.kubeconfig
#                              kubectl config current-context     # the value for --child-context
# Options
#   --replace                overwrite a Secret that already exists (without it an existing Secret
#                            is refused)
#   --paste                  do not open a listener: after approving, copy the address the browser
#                            lands on (http://127.0.0.1:.../callback?code=...) or just the code, and
#                            paste it when asked. For when the browser is on another machine.
#   --zendesk-url <url>      default https://krateo.zendesk.com (http is accepted only for 127.0.0.1)
#   --redirect-port <port>   default 8765; http://127.0.0.1:<port>/callback must be a redirect URL
#                            of the OAuth client
#   --timeout <seconds>      how long to wait for the redirect, default 300
#   --verify-only            do not authorize: only check the Secret's shape and label in the child
#   -h, --help
#
# Who runs it: a platform operator, once per tenant, with a browser signed in to Zendesk as the tenant's
# support-contact END USER. Never sign in as an agent or admin: the script checks the role of the
# user the token belongs to and refuses an agent or admin.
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

INSTANCE=""; CLIENT_ID=""; CTX=""; REPLACE=0; PASTE=0; VERIFY_ONLY=0
BASE="https://krateo.zendesk.com"; PORT=8765; TIMEOUT=300
SECRET_NAME="zendesk-request-token"
SCOPE="requests:read requests:write"
# What the rotation contract asks for: 48 h access tokens, 30 day refresh tokens.
EXPIRES_IN=172800; REFRESH_EXPIRES_IN=2592000

while [ $# -gt 0 ]; do
	case "$1" in
	--instance) INSTANCE="${2:-}"; shift 2 ;;
	--client-id) CLIENT_ID="${2:-}"; shift 2 ;;
	--child-context) CTX="${2:-}"; shift 2 ;;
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
[ -n "$CTX" ] || die "--child-context is required"
[ "$VERIFY_ONLY" = 1 ] || [ -n "$CLIENT_ID" ] || die "--client-id is required"
[[ "$INSTANCE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "--instance must be a DNS label"
NS="zendesk-${INSTANCE}"
[ "${#NS}" -le 63 ] || die "namespace $NS is longer than 63 characters"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "--redirect-port must be an integer"
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die "--timeout must be an integer"
case "$BASE" in
https://*) ;;
http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*) ;;
*) die "--zendesk-url must be https (http only for 127.0.0.1)" ;;
esac
REDIRECT_URI="http://127.0.0.1:${PORT}/callback"

kc() { kubectl --context "$CTX" "$@"; }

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

# Reads the requests the token can list (the requests:* scope cannot read /users/me) with the
# requester and the organization sideloaded, and prints "<role> <organization name>" for the
# requester of the first request; "none" when the token lists no request yet. The token comes in
# $1 (a shell variable) and reaches curl through stdin.
whoami_role() {
	local tok="$1" out status body
	out="$(printf 'header = "Authorization: Bearer %s"\n' "$tok" |
		curl -sS -K - -o /dev/stdout -w '\n%{http_code}' "$BASE/api/v2/requests.json?include=users,organizations" 2>/dev/null)" || return 2
	status="${out##*$'\n'}"; body="${out%$'\n'*}"; unset out
	[ "$status" = 200 ] || { echo "GET /api/v2/requests failed (HTTP $status)" >&2; return 2; }
	printf '%s' "$body" | jq -r '
		if (.requests | length) == 0 then "none" else
		.requests[0] as $r
		| ((.users // []) | map(select(.id == $r.requester_id)) | .[0]) as $u
		| ((.organizations // []) | map(select(.id == $r.organization_id)) | .[0]) as $o
		| "\($u.role // "unknown") \($o.name // "none")" end' 2>/dev/null
}

check_role() { # $1 token; prints the verdict, returns 0 ok, 3 refused, 2 error
	local res role org
	res="$(whoami_role "$1")" || { echo "error: could not read the requests API with the token" >&2; return 2; }
	if [ "$res" = none ]; then
		echo "warning: the token lists no request yet, so the requester's role cannot be checked."
		echo "         After the first test request from the child portal, check in the Zendesk agent UI that"
		echo "         its requester is the support-contact end user."
		return 0
	fi
	role="${res%% *}"; org="${res#* }"
	echo "requester role: $role; organization: $org"
	case "$role" in
	end-user) return 0 ;;
	*) return 3 ;;
	esac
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
    os._exit(1)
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
	code="$(python3 -I -c "$LISTENER" "$PORT" "$state" "$TIMEOUT")" || die "no authorization code received"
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
	die "the code exchange failed: $err (HTTP $status). Nothing was written."
fi
printf '%s' "$RESP" | jq -e '(.access_token|type)=="string" and (.refresh_token|type)=="string"' >/dev/null 2>&1 ||
	{ unset RESP; die "the token response lacks access_token or refresh_token. Nothing was written."; }
printf '%s' "$RESP" | jq -r '"granted: access token \(.expires_in // "?") s, refresh token \(.refresh_token_expires_in // "?") s"' 2>/dev/null
granted_ok="$(printf '%s' "$RESP" | jq -r --argjson e "$EXPIRES_IN" --argjson re "$REFRESH_EXPIRES_IN" '(.expires_in == $e) and (.refresh_token_expires_in == $re)' 2>/dev/null || echo false)"
[ "$granted_ok" = true ] || echo "warning: Zendesk granted other lifetimes than the rotation contract asks for ($EXPIRES_IN s / $REFRESH_EXPIRES_IN s); the rotation re-requests them at its first refresh."

# ---------------------------------------------------------------- 5a. who does the token belong to
# Checked BEFORE anything is written: an agent or admin token never reaches the child.
tok="$(printf '%s' "$RESP" | jq -r '.access_token' 2>/dev/null)"
rc=0; check_role "$tok" || rc=$?
unset tok
if [ "$rc" = 3 ]; then
	unset RESP
	cat >&2 <<EOF
ABORT: the token belongs to a Zendesk user whose role is not end-user. Nothing was written to the child.
Revoke the grant now: in Zendesk Admin Center, Apps and integrations, APIs, Zendesk API, OAuth clients,
open the client and revoke the access tokens it issued (or sign in as that user and revoke the
authorization under their profile's Authorized apps), then redo this with the browser signed in as the
support-contact END USER.
EOF
	exit 3
fi
[ "$rc" = 0 ] || { unset RESP; exit 2; }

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
