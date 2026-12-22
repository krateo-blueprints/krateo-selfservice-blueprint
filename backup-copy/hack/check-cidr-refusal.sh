#!/usr/bin/env bash
# Drives every CIDR spelling through the chart's own CIDR parser (templates/_helpers.tpl) with the values schema SWITCHED OFF, so that the
# render-time refusal is proven on its own and not hidden behind the schema: a prefix length of 0 in any spelling, and a malformed CIDR,
# fail the render naming the value; valid CIDRs render. Needs helm >= 3.16. Run from the repository root.
set -euo pipefail
chart=backup-copy
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -R "$chart" "$tmp/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$tmp/chart/Chart.yaml"; rm -f "$tmp/chart/Chart.yaml.bak"
ok='{cidrs: ["10.0.0.0/8"]}'
job() { # $1 = source egress, $2 = destination egress
  printf '{name: rec, schedule: "7 * * * *", layout: locked-versions, source: {endpoint: "http://s:9000", bucket: bkt, credentialsSecretRef: {name: s}, egress: %s}, destination: {endpoint: "https://d.example.invalid", bucket: bkt2, prefix: copy/rec, conditionalWrite: ifNoneMatch, credentialsSecretRef: {name: d}, egress: %s}}' "$1" "$2"
}
fail=0
render() { # $1 = where the CIDR sits, $2 = the CIDR: helm's stderr is printed, its status returned
  local api='{cidrs: ["10.96.0.1/32"]}' dns='[]' src="$ok" dst="$ok"
  case "$1" in
    api)   api="{cidrs: [\"$2\"]}" ;;
    apito) api="{to: [{ipBlock: {cidr: \"$2\"}}]}" ;;
    dns)   dns="[\"$2\"]" ;;
    src)   src="{cidrs: [\"$2\"]}" ;;
    dst)   dst="{to: [{ipBlock: {cidr: \"$2\"}}]}" ;;
  esac
  printf '{networkPolicy: {apiServer: %s, dnsCIDRs: %s}, jobs: [%s]}\n' "$api" "$dns" "$(job "$src" "$dst")" > "$tmp/values.yaml"
  # shellcheck disable=SC2069 # stderr is wanted, stdout is not
  helm template bc "$tmp/chart" --skip-schema-validation -f "$tmp/values.yaml" 2>&1 >/dev/null
}
refuse() { # where cidr expected-fragment
  local out
  if out="$(render "$1" "$2")"; then echo "FAIL: $1 accepted $2"; fail=1
  elif ! grep -q -- "$3" <<<"$out"; then echo "FAIL: $1 refused $2 for another reason: $out"; fail=1
  else echo "ok: $1 refuses $2"; fi
}
accept() {
  local out
  if out="$(render "$1" "$2")"; then echo "ok: $1 accepts $2"; else echo "FAIL: $1 refused $2: $out"; fail=1; fi
}
zero=(0.0.0.0/0 ::/0 1.2.3.4/0 0::0/0 0:0:0:0:0:0:0:0/0 ::0/0 0.0.0.0/00 ::/000 ::ffff:1.2.3.4/0 2001:db8::/0)
bad=(10.0.0.0 10.0.0.0/33 300.1.1.1/8 10.0.0/8 010.0.0.0/8 1::2::3/64 1:2:3:4:5:6:7:8:9/64 1:2:3:4:5:6:7/64 :::/64 ::12345/64 ::1/129 10.0.0.0/abc 10.0.0.0/ /8 ::1.2.3/64 not-a-cidr)
good=(10.0.0.0/8 0.0.0.0/1 128.0.0.0/1 fd00::/8 ::1/128 2001:db8::/32 2001:db8:0:0:0:0:0:1/64 ::ffff:1.2.3.4/96 1:2:3:4:5:6:7::/64 ::/1)
for where in api apito dns src dst; do
  for c in "${zero[@]}"; do refuse "$where" "$c" "prefix length 0.*publicInternet\|prefix length 0"; done
  for c in "${bad[@]}"; do refuse "$where" "$c" "is not a CIDR\|prefix length\|not a valid\|not a decimal"; done
  for c in "${good[@]}"; do accept "$where" "$c"; done
done
# egress.publicInternet: the pieces the parser decides, with the schema off (the schema refuses most of these first)
pi_render() { # $1 = egress of the destination (a flow mapping), $2 = its endpoint
  printf '{networkPolicy: {apiServer: {cidrs: ["10.96.0.1/32"]}}, jobs: [%s]}\n' "$(job "$ok" "$1" | sed "s#https://d.example.invalid#$2#")" > "$tmp/values.yaml"
  # shellcheck disable=SC2069 # stderr is wanted, stdout is not
  helm template bc "$tmp/chart" --skip-schema-validation -f "$tmp/values.yaml" 2>&1 >/dev/null
}
pi_expect() { # name, egress, endpoint, fragment of the error ("" = must render)
  local out rc=0; out="$(pi_render "$2" "$3")" || rc=$?
  if [ -z "$4" ]; then
    if [ "$rc" = 0 ]; then echo "ok: $1"; else echo "FAIL: $1 refused: $out"; fail=1; fi
  elif [ "$rc" != 0 ] && grep -q -- "$4" <<<"$out"; then echo "ok: $1"; else echo "FAIL: $1 (rc=$rc): $out"; fail=1; fi
}
pi_expect "publicInternet alone, https" '{publicInternet: true}' https://s3.example.invalid ""
pi_expect "publicInternet with a valid exceptExtra" '{publicInternet: true, exceptExtra: ["203.0.113.0/24"]}' https://s3.example.invalid ""
pi_expect "publicInternet with cidrs" '{publicInternet: true, cidrs: ["198.51.100.0/24"]}' https://s3.example.invalid "publicInternet is true and cidrs is also set"
pi_expect "publicInternet with an http endpoint" '{publicInternet: true}' http://s3.example.invalid "is not https"
pi_expect "exceptExtra alone" '{cidrs: ["198.51.100.0/24"], exceptExtra: ["203.0.113.0/24"]}' https://s3.example.invalid "set without publicInternet"
pi_expect "exceptExtra /0" '{publicInternet: true, exceptExtra: ["0.0.0.0/0"]}' https://s3.example.invalid "exceptExtra\[0\] has prefix length 0"
pi_expect "exceptExtra /00" '{publicInternet: true, exceptExtra: ["10.0.0.0/00"]}' https://s3.example.invalid "prefix length 0"
pi_expect "exceptExtra IPv6" '{publicInternet: true, exceptExtra: ["2001:db8::/32"]}' https://s3.example.invalid "is IPv6"
pi_expect "exceptExtra malformed" '{publicInternet: true, exceptExtra: ["300.1.1.1/8"]}' https://s3.example.invalid "exceptExtra\[0\] has an address"
exit "$fail"
