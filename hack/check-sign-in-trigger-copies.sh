#!/usr/bin/env bash
# tenant-onboarding and user-layouts start from the same sign-in, by the same text: templates/_sign-in-trigger.tpl and files/relabel.py stand
# in both charts, and their noAccess, trigger and person defaults must agree. Fails when a copy differs. --self-test plants a difference.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
section(){ awk -v k="$2:" '$0 ~ "^"k {f=1; print; next} f && /^[^ #]/ {exit} f && !/^ *#/ && NF {print}' "$1"; }
check(){ # <root>
  local f k a b rc=0
  for f in templates/_sign-in-trigger.tpl files/relabel.py; do
    [ -s "$1/tenant-onboarding/$f" ] && cmp "$1/tenant-onboarding/$f" "$1/user-layouts/$f" || { echo "FAIL: $f differs between the two charts"; rc=1; }
  done
  for k in noAccess trigger person relabel; do
    a="$(section "$1/tenant-onboarding/values.yaml" "$k")"; b="$(section "$1/user-layouts/values.yaml" "$k")"
    [ -n "$a" ] && [ "$a" = "$b" ] || { echo "FAIL: the defaults of '$k' differ between the two charts, or could not be read"; rc=1; }
  done
  # Helm refuses a namespace that another release owns: the two comparisons need one each.
  a="$(section "$1/tenant-onboarding/values.yaml" compare | grep namespace:)"; b="$(section "$1/user-layouts/values.yaml" compare | grep namespace:)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ] || { echo "FAIL: compare.namespace is the same in the two charts, or could not be read"; rc=1; }
  # The program waits for this very sentence of the admission policy.
  a="$(sed -n 's/^RULE_TEXT = "\(.*\)"$/\1/p' "$1/tenant-onboarding/files/relabel.py")"
  [ -n "$a" ] && grep -qF "message: \"$a\"" "$1/tenant-onboarding/templates/_sign-in-trigger.tpl" || { echo "FAIL: relabel.py waits for a sentence the admission policy does not say"; rc=1; }
  return $rc
}
if [ "${1:-}" = "--self-test" ]; then
  t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
  fresh(){ rm -rf "$t/r"; mkdir -p "$t/r"; cp -R "$here/tenant-onboarding" "$here/user-layouts" "$t/r/"; }
  fresh; check "$t/r" >/dev/null || { echo "FAIL self-test: equal copies were refused"; exit 1; }
  fresh; echo "# x" >> "$t/r/user-layouts/files/relabel.py"
  if check "$t/r" >/dev/null 2>&1; then echo "FAIL self-test: a different program was accepted"; exit 1; fi
  fresh; sed -i.b 's/^trigger: secret/trigger: person/' "$t/r/user-layouts/values.yaml"
  if check "$t/r" >/dev/null 2>&1; then echo "FAIL self-test: a different default was accepted"; exit 1; fi
  fresh; sed -i.b 's/namespace: krateo-layouts-compare/namespace: krateo-onboarding-compare/' "$t/r/user-layouts/values.yaml"
  if check "$t/r" >/dev/null 2>&1; then echo "FAIL self-test: one namespace for both comparisons was accepted"; exit 1; fi
  fresh; for c in tenant-onboarding user-layouts; do sed -i.b 's/message: "the relabel job changes labels only"/message: "something else"/' "$t/r/$c/templates/_sign-in-trigger.tpl"; done
  if check "$t/r" >/dev/null 2>&1; then echo "FAIL self-test: another sentence in the admission policy was accepted"; exit 1; fi
  echo "PASS self-test"; exit 0
fi
check "$here" && echo "PASS: both charts start from the same sign-in text"
