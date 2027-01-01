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
  echo "PASS self-test"; exit 0
fi
check "$here" && echo "PASS: both charts start from the same sign-in text"
