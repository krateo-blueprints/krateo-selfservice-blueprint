#!/usr/bin/env bash
# The cause text shown for a customer's platform names the field and the reason, never the rejected value.
# One text (hack/cause-redact.jq) lives in three places that are released separately, so this check keeps them identical and runs
# the child reporter's REAL jq program (cut out of chart/templates/_installer-cause.tpl) over planted values, with a control.
# Needs jq only. Planted values are invented.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# 1. the same text in the three places
norm() { sed -e 's/^[[:space:]]*//' ; }
block() { sed -n '/# redact: begin/,/# redact: end/p' "$1" | norm; }
canon=$(norm < "$here/cause-redact.jq")
for f in chart/templates/_installer-cause.tpl selfservice-status/templates/restaction.yaml child-platform-status/templates/restaction.platform-status.yaml; do
  [ "$(block "$repo/$f")" = "$canon" ] && ok "the redaction text in $f is hack/cause-redact.jq" || bad "the redaction text in $f differs from hack/cause-redact.jq"
done

# 2. the child reporter's real program
sed -n '/# redact: begin/,/# cause-program: end/p' "$repo/chart/templates/_installer-cause.tpl" | norm > "$work/prog.jq"
[ -s "$work/prog.jq" ] && jq -n -f "$work/prog.jq" > /dev/null 2>&1 || { echo "FAIL: the reporter's program was not found or does not compile"; exit 1; }
# the old filter, the control
cat > "$work/old.jq" <<'JQ'
.message |= ((. // "") | gsub("[\\x00-\\x1f\\x7f]+"; " ") | gsub("://[^/\\s@]+@"; "://***@") | .[:1500])
JQ
msg_new() { jq -nc --arg m "$1" '{state:"notReady",source:"CompositionDefinition/installer",reason:"Failed",message:$m}' | jq -c -f "$work/prog.jq" | jq -r .message; }
msg_old() { jq -nc --arg m "$1" '{state:"notReady",source:"CompositionDefinition/installer",reason:"Failed",message:$m}' | jq -c -f "$work/old.jq" | jq -r .message; }

# case: raw message | the invented value that must not show | a field name that must stay
cases=(
 'Secret "app-creds" is invalid: data[token]: Invalid value: "Y2hhcnQtdGVzdC1pbnZlbnRlZC12YWx1ZS1ub3QtcmVhbC0wMTIzNDU2Nzg5": illegal base64 data at input byte 4|Y2hhcnQtdGVzdC1pbnZlbnRlZC12YWx1ZS1ub3Q|data[token]'
 'unable to build kubernetes objects from release manifest: Secret "app-creds" is invalid: stringData: Invalid value: {"note":"plain-invented-17","user":"demo"}|plain-invented-17|stringData'
 'Deployment.apps "web" is invalid: spec.template.spec.containers[0].env[0].value: Invalid value: {"name":"MODE","value":"invented-env-value-23","image":"ghcr.io/example/web:1.0"}|invented-env-value-23|spec.template.spec.containers[0].env[0].value'
 'PodSpec.spec.template.spec.containers: json: cannot unmarshal string into Go struct field of type []v1.Container, value {"name":"web","env":[{"name":"K","value":"invented-unmarshal-31"}]}|invented-unmarshal-31|PodSpec.spec.template.spec.containers'
 'cannot patch "web" with kind Deployment: Operation cannot be fulfilled, conflict with "helm": {"spec":{"template":{"spec":{"containers":[{"env":[{"name":"K","value":"invented-conflict-47"}]}]}}}}|invented-conflict-47|cannot patch "web" with kind Deployment'
 'error in "manifest.yaml": unable to decode, json: cannot unmarshal object, {"data":{"k":"invented-decode-59"}}|invented-decode-59|error in "manifest.yaml"'
 'Secret "app-creds" is invalid: patch: {"data":{"note":"aW52ZW50ZWQtcGF0Y2gtNjM="}}|aW52ZW50ZWQtcGF0Y2gtNjM|Secret "app-creds" is invalid'
 'Service "web" is invalid: spec.type: Unsupported value: "InventedType-81": supported values: "ClusterIP", "NodePort"|InventedType-81|spec.type'
 'Secret "app-creds" is invalid: data[k]: Duplicate value: "invented-dup-92"|invented-dup-92|data[k]'
 'the stored token is Zm9vYmFyaW52ZW50ZWR2YWx1ZWZvcnRlc3Rvbmx5MDEyMzQ1Njc4OTAxMjM0NTY3ODk and was refused|Zm9vYmFyaW52ZW50ZWR2YWx1ZWZvcnRlc3Rvbmx5|the stored token is'
)
i=0
for c in "${cases[@]}"; do
  i=$((i+1)); raw=${c%%|*}; rest=${c#*|}; val=${rest%%|*}; field=${rest#*|}
  out=$(msg_new "$raw"); old=$(msg_old "$raw")
  if printf '%s' "$out" | grep -qF -- "$val"; then bad "case $i: the rejected value is still in the cause: $out"
  elif ! printf '%s' "$out" | grep -qF -- "$field"; then bad "case $i: the field name or the reason was lost ($field): $out"
  else ok "case $i: the value is gone, '$field' stays"; fi
  printf '%s' "$old" | grep -qF -- "$val" && ok "case $i control: the old filter lets the value through" || bad "case $i control: the old filter did NOT show the value, so this case proves nothing"
done

# ordinary messages stay word for word
for m in "image can't be pulled: ghcr.io/example/app:1.2.3 not found" "waiting for the installer to become ready" "quota exceeded: requested cpu=2, used cpu=7, limited cpu=8" \
         "chart could not be read: failed to resolve reference ghcr.io/krateo-platformops/charts/installer:0.3.957: dial tcp: lookup ghcr.io on 10.96.0.10:53: server misbehaving"; do
  [ "$(msg_new "$m")" = "$m" ] && ok "ordinary text unchanged: ${m:0:40}..." || bad "ordinary text changed: $m -> $(msg_new "$m")"
done
# reason and source go through the same text; a list of sections of the reporter's output keeps its keys
r=$(jq -nc '{state:"notReady",source:"Installer/x {\"a\":\"invented-src-71\"}",reason:"Invalid value: invented-reason-83",message:"m"}' | jq -c -f "$work/prog.jq")
printf '%s' "$r" | grep -q 'invented-src-71\|invented-reason-83' && bad "reason or source still carries a value: $r" || ok "reason and source carry no value"
[ "$(printf '%s' "$r" | jq -r '.state')" = notReady ] && ok "state is untouched" || bad "state changed"
# a missing source and an empty message do not break the program
[ "$(jq -nc '{state:"ok",reason:"",message:""}' | jq -c -f "$work/prog.jq" | jq -c '[.message,.reason,.source]')" = '["","",""]' ] && ok "empty message, reason and absent source give empty strings" || bad "empty input"
# the cut at 1,500 still applies after the redaction
long=$(printf 'word %.0s' $(seq 1 600))
[ "$(msg_new "$long" | jq -R 'length')" = 1500 ] && ok "a long ordinary text is still cut at 1500" || bad "the 1500 cut changed"
exit $fail
