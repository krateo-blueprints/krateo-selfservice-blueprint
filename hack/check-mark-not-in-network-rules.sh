#!/usr/bin/env bash
# Fails if a template that renders a network policy selects by the tenant mark. The mark is for display only; network rules select by the platform's own namespaces.
#   hack/check-mark-not-in-network-rules.sh [--self-test]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scan() { # root -> exit 1 when a network template names the mark
  local root=$1 label files f bad=0
  label="$(awk '/^tenantMark:/{f=1;next} f&&/^  label:/{print $2; exit}' "$root/tenant-onboarding/values.yaml")"
  [ -n "$label" ] || { echo "FAIL: no tenantMark.label in tenant-onboarding/values.yaml"; return 2; }
  files="$(grep -rlE 'kind: *(NetworkPolicy|CiliumNetworkPolicy|CiliumClusterwideNetworkPolicy)|"NetworkPolicy"' "$root" --include='*.yaml' --include='*.tpl' --exclude-dir=tests --exclude-dir=.git 2>/dev/null || true)"
  # the label itself, not a longer name that starts with it (krateo.io/tenant-username is another label): not followed by a name character
  re="$(printf '%s' "$label" | sed 's/[.]/\\./g')([^-A-Za-z0-9_.]|$)"   # the label contains letters, dots, slashes and dashes: only the dot is special
  for f in $files; do
    if grep -nE "$re" "$f" >/dev/null; then echo "FAIL: $f names the tenant mark $label"; grep -nE "$re" "$f" | head -3; bad=1; fi
  done
  [ "$bad" = 0 ] && echo "PASS: $(echo "$files" | wc -w | tr -d ' ') files that render network rules, none names $label"
  return "$bad"
}
if [ "${1:-}" = "--self-test" ]; then
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/tenant-onboarding" "$tmp/chart/templates"
  printf 'tenantMark:\n  label: example.test/tenant\n  value: "true"\n' > "$tmp/tenant-onboarding/values.yaml"
  printf 'kind: NetworkPolicy\nspec:\n  podSelector:\n    matchLabels:\n      other: x\n' > "$tmp/chart/templates/np.yaml"
  scan "$tmp" >/dev/null || { echo "FAIL self-test: a rule that does not name the mark was refused"; exit 1; }
  printf 'kind: NetworkPolicy\nspec:\n  podSelector:\n    matchLabels:\n      example.test/tenant-username: x\n' > "$tmp/chart/templates/np.yaml"
  scan "$tmp" >/dev/null || { echo "FAIL self-test: a longer label that starts with the mark's name was refused"; exit 1; }
  printf 'kind: NetworkPolicy\nspec:\n  podSelector:\n    matchLabels:\n      example.test/tenant: "true"\n' > "$tmp/chart/templates/np.yaml"
  if scan "$tmp" >/dev/null; then echo "FAIL self-test: a rule that selects by the mark was accepted (negative control)"; exit 1; fi
  echo "PASS self-test: a negative-control rule that selects by the mark is refused, one that does not is accepted"
  exit 0
fi
scan "$here"
