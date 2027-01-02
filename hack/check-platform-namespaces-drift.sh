#!/usr/bin/env bash
# The platform's own namespaces exist in three charts (the third is selfservice-status, platformNamespaces): selfservice-krateo (the host rules; tenantIsolation.tenantPolicy.platformNamespaces plus the two
# incident-provider namespaces the chart adds, helper incidentNamespaces) and tenant-onboarding (tenantNetworkIsolation.platformNamespaces, the trigger of
# the per-tenant rule). A namespace missing in the first is cut off from the platform; this fails when the two differ.
#   hack/check-platform-namespaces-drift.sh [--incident-values FILE] [--self-test]
# --incident-values: incident-provider's values.yaml (the chart the installer pins): its checks.namespace and apply.recordsNamespace must be the two
# namespaces the helper names.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lists() { # root -> prints "A:<sorted chart list>" and "B:<sorted onboarding list>"
  local r=$1 a b c
  a="$( { awk '/^  tenantPolicy:/{f=1} f&&/^    platformNamespaces:/{g=1;next} g&&/^      - /{print $2;next} g{exit}' "$r/chart/values.yaml"
          awk '/define "selfservice-krateo.incidentNamespaces"/{f=1;next} f&&/^(checks|records): /{print $2;next} f&&/^\{\{- end/{exit}' "$r/chart/templates/_tenant_isolation.tpl"; } | sort -u | tr '\n' ' ')"
  b="$(awk '/^tenantNetworkIsolation:/{f=1} f&&/^  platformNamespaces:/{g=1;next} g&&/^    - /{print $2;next} g{exit}' "$r/tenant-onboarding/values.yaml" | sort -u | tr '\n' ' ')"
  c="$(awk '/^platformNamespaces:/{g=1;next} g&&/^  - /{print $2;next} g{exit}' "$r/selfservice-status/values.yaml" | sort -u | tr '\n' ' ')"
  [ -n "$c" ] || { echo "FAIL: could not read the list of selfservice-status"; return 2; }
  [ -n "$a" ] && [ -n "$b" ] || { echo "FAIL: could not read a list (chart: '$a', tenant-onboarding: '$b')"; return 2; }
  if [ "$a" != "$b" ]; then echo "FAIL: the lists differ. selfservice-krateo (with the incident namespaces): $a| tenant-onboarding: $b"; return 1; fi
  if [ "$a" != "$c" ]; then echo "FAIL: the lists differ. selfservice-krateo (with the incident namespaces): $a| selfservice-status: $c"; return 1; fi
  echo "PASS: the three charts list the same platform namespaces: $a"
}
incident() { # root values-file
  local r=$1 f=$2 want got
  want="$(awk '/define "selfservice-krateo.incidentNamespaces"/{f=1;next} f&&/^(checks|records): /{print $1 $2;next} f&&/^\{\{- end/{exit}' "$r/chart/templates/_tenant_isolation.tpl" | sort | tr '\n' ' ')"
  got="checks:$(awk '/^checks:/{f=1;next} f&&/^  namespace:/{print $2;exit} f&&/^[a-z]/{exit}' "$f") records:$(awk '/^apply:/{f=1;next} f&&/^  recordsNamespace:/{print $2;exit} f&&/^[a-z]/{exit}' "$f") "
  got="$(printf '%s\n' $got | sort | tr '\n' ' ')"
  [ "$want" = "$got" ] || { echo "FAIL: incident-provider names '$got' and the chart's helper says '$want'"; return 1; }
  echo "PASS: the helper's incident-provider namespaces match the chart's values ($want)"
}
if [ "${1:-}" = "--self-test" ]; then
  t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
  mkdir -p "$t/chart/templates" "$t/tenant-onboarding" "$t/selfservice-status"
  printf 'platformNamespaces:\n  - one\n  - two\n  - c\n  - r\n' > "$t/selfservice-status/values.yaml"
  printf 'x:\n  tenantPolicy:\n    platformNamespaces:\n      - one\n      - two\n' > "$t/chart/values.yaml"
  printf '{{- define "selfservice-krateo.incidentNamespaces" -}}\nchecks: c\nrecords: r\n{{- end -}}\n' > "$t/chart/templates/_tenant_isolation.tpl"
  printf 'tenantNetworkIsolation:\n  platformNamespaces:\n    - one\n    - two\n    - c\n    - r\n' > "$t/tenant-onboarding/values.yaml"
  sed -i.b 's/^x:/tenantIsolation:/' "$t/chart/values.yaml"
  lists "$t" >/dev/null || { echo "FAIL self-test: equal lists were refused"; exit 1; }
  printf 'tenantNetworkIsolation:\n  platformNamespaces:\n    - one\n    - two\n    - c\n' > "$t/tenant-onboarding/values.yaml"
  if lists "$t" >/dev/null; then echo "FAIL self-test: a negative-control difference was accepted"; exit 1; fi
  printf 'tenantNetworkIsolation:\n  platformNamespaces:\n    - one\n    - two\n    - c\n    - r\n' > "$t/tenant-onboarding/values.yaml"
  printf 'platformNamespaces:\n  - one\n  - two\n  - c\n' > "$t/selfservice-status/values.yaml"
  if lists "$t" >/dev/null; then echo "FAIL self-test: a difference of selfservice-status was accepted"; exit 1; fi
  printf 'checks:\n  namespace: c\napply:\n  recordsNamespace: r\n' > "$t/iv.yaml"
  incident "$t" "$t/iv.yaml" >/dev/null || { echo "FAIL self-test: matching incident values were refused"; exit 1; }
  printf 'checks:\n  namespace: c\napply:\n  recordsNamespace: other\n' > "$t/iv.yaml"
  if incident "$t" "$t/iv.yaml" >/dev/null; then echo "FAIL self-test: a negative-control incident namespace difference was accepted"; exit 1; fi
  echo "PASS self-test: a negative-control difference between the lists, and one against incident-provider, are refused"; exit 0
fi
rc=0; lists "$here" || rc=1
if [ "${1:-}" = "--incident-values" ]; then incident "$here" "${2:?file}" || rc=1; fi
exit "$rc"
