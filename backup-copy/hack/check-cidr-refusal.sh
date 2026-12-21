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
  for c in "${zero[@]}"; do refuse "$where" "$c" "prefix length 0"; done
  for c in "${bad[@]}"; do refuse "$where" "$c" "$c"; done
  for c in "${good[@]}"; do accept "$where" "$c"; done
done
exit "$fail"
