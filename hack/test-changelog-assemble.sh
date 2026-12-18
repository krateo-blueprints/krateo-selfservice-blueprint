#!/usr/bin/env bash
# Tests for hack/changelog-assemble.sh: deterministic assembly, the empty no-op, malformed fragments, the release gate.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; A="$here/changelog-assemble.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
n=0; bad=0
ok()  { n=$((n+1)); echo "ok   $*"; }
nok() { n=$((n+1)); bad=$((bad+1)); echo "FAIL $*"; }
expect_rc() { # DESC WANT_RC CMD...
  local d="$1" want="$2"; shift 2
  "$@" > "$tmp/out" 2>&1; local rc=$?
  if { [ "$want" = 0 ] && [ $rc = 0 ]; } || { [ "$want" != 0 ] && [ $rc != 0 ]; }; then ok "$d"; else nok "$d (rc=$rc)"; cat "$tmp/out"; fi
}
mk() { # DIR: a fresh tree with a CHANGELOG and no fragments
  rm -rf "$1"; mkdir -p "$1/changelog.d"
  printf '# Changelog\n\n## Unreleased\n\n## 1.0.0\n\n- old entry\n' > "$1/CHANGELOG.md"
}
frag() { printf '%b' "$3" > "$1/changelog.d/$2.md"; }
run() { (cd "$1" && shift && bash "$A" "$@" --dir changelog.d --changelog CHANGELOG.md); }

# 1. deterministic: the same set, created in two different orders, assembles to identical bytes, in file-name order
for t in one two; do
  mk "$tmp/$t"
  if [ $t = one ]; then order="zeta alpha mid brk"; else order="brk mid alpha zeta"; fi
  for s in $order; do
    case $s in
      zeta)  frag "$tmp/$t" zeta  '- zeta plain\n  continuation line\n' ;;
      alpha) frag "$tmp/$t" alpha '### Fixed\n- alpha fix\n' ;;
      mid)   frag "$tmp/$t" mid   '- mid plain\n' ;;
      brk)   frag "$tmp/$t" brk   'BREAKING\n- brk breaking\n' ;;
    esac
  done
  printf '# readme, never assembled\n' > "$tmp/$t/changelog.d/README.md"
  expect_rc "assemble ($t order)" 0 run "$tmp/$t" 1.2.3
done
cmp -s "$tmp/one/CHANGELOG.md" "$tmp/two/CHANGELOG.md" && ok "same set, any creation order: identical bytes" || nok "output depends on order"
want='# Changelog

## Unreleased

## 1.2.3

- mid plain
- zeta plain
  continuation line

### Breaking

- brk breaking

### Fixed

- alpha fix

## 1.0.0

- old entry'
[ "$(cat "$tmp/one/CHANGELOG.md")" = "$want" ] && ok "exact output (plain by name, then Breaking, Fixed; older sections untouched)" || { nok "exact output"; cat "$tmp/one/CHANGELOG.md"; }
[ "$(ls "$tmp/one/changelog.d")" = README.md ] && ok "fragments deleted, README kept" || nok "fragments left: $(ls "$tmp/one/changelog.d")"
expect_rc "verify-release passes once assembled" 0 run "$tmp/one" --verify-release 1.2.3
expect_rc "verify-release fails for another version" 1 run "$tmp/one" --verify-release 1.2.4
expect_rc "assembling the same version twice is refused" 1 run "$tmp/one" 1.2.3

# 2. the empty set is a no-op
mk "$tmp/empty"; cp "$tmp/empty/CHANGELOG.md" "$tmp/empty.before"
expect_rc "empty set exits 0" 0 run "$tmp/empty" 1.2.3
cmp -s "$tmp/empty.before" "$tmp/empty/CHANGELOG.md" && ok "empty set leaves CHANGELOG.md byte-identical" || nok "empty set changed the file"
expect_rc "verify-release fails with no heading and no fragment" 1 run "$tmp/empty" --verify-release 1.2.3

# 3. existing Unreleased text is carried into the version section, Unreleased is left empty
mk "$tmp/legacy"; printf '# Changelog\n\n## Unreleased\n\n- legacy bullet\n\n## 1.0.0\n\n- old entry\n' > "$tmp/legacy/CHANGELOG.md"
frag "$tmp/legacy" new '- new bullet\n'
expect_rc "legacy Unreleased text assembles" 0 run "$tmp/legacy" 2.0.0
grep -q '^### Carried over from Unreleased$' "$tmp/legacy/CHANGELOG.md" && ok "legacy text carried over" || nok "legacy text lost"
awk '/^## Unreleased/{u=1;next} /^## /{u=0} u&&NF{bad=1} END{exit bad}' "$tmp/legacy/CHANGELOG.md" && ok "Unreleased left empty" || nok "Unreleased not empty"

# 4. malformed fragments fail and leave the tree untouched
badcase() { # DESC FILE-BODY [NAME]
  mk "$tmp/m"; frag "$tmp/m" good '- good one\n'; frag "$tmp/m" "${3:-broken}" "$2"
  cp "$tmp/m/CHANGELOG.md" "$tmp/m.before"
  expect_rc "malformed: $1" 1 run "$tmp/m" 9.9.9
  cmp -s "$tmp/m.before" "$tmp/m/CHANGELOG.md" && [ -f "$tmp/m/changelog.d/good.md" ] && ok "  tree untouched after: $1" || nok "  tree changed after: $1"
  expect_rc "  --check also refuses: $1" 1 run "$tmp/m" --check
}
badcase "empty file" ''
badcase "category only" '### Fixed\n'
badcase "text that is not a bullet" 'just prose\n'
badcase "second category line" '### Fixed\n- a\n### Added\n- b\n'
badcase "heading inside the body" '- a\n## Unreleased\n'
badcase "unknown category" '### Misc\n- a\n'
badcase "empty bullet" '- \n'
badcase "carriage return" '- a\r\n'
badcase "bad slug" '- a\n' 'Bad_Name'
badcase "invalid UTF-8" '- \xff\n'
mk "$tmp/v"; frag "$tmp/v" a '- a\n'
expect_rc "bad version refused" 1 run "$tmp/v" v1.2.3
printf '# Changelog\n' > "$tmp/v/CHANGELOG.md"
expect_rc "CHANGELOG without Unreleased refused" 1 run "$tmp/v" 1.2.3
mk "$tmp/v"; frag "$tmp/v" a '- a\n'; frag "$tmp/v" b '- b\n'
expect_rc "verify-release fails while fragments remain" 1 run "$tmp/v" --verify-release 1.0.0

echo "$((n-bad))/$n passed"; [ $bad = 0 ]
