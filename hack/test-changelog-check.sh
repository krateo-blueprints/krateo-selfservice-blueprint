#!/usr/bin/env bash
# Tests for hack/changelog-check.sh on throwaway git repositories (no network, no GitHub).
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
n=0; bad=0
git_() { git -C "$r" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
r="$tmp/repo"; mkdir -p "$r/changelog.d" "$r/hack"
cp "$here/changelog-assemble.sh" "$here/changelog-assemble.py" "$here/changelog-check.sh" "$r/hack/"
printf '# Changelog\n\n## Unreleased\n\n- legacy bullet\n\n## 1.0.0\n\n- old entry\n' > "$r/CHANGELOG.md"
printf 'format\n' > "$r/changelog.d/README.md"
git -C "$r" init -q -b main && git_ add -A && git_ commit -q -m base
base="$(git -C "$r" rev-parse HEAD)"

try() { # DESC WANT(pass|fail) -- evaluates the working tree changes as one commit on top of base
  local d="$1" want="$2" rc
  git_ add -A && git_ commit -q --allow-empty -m "case: $d"
  (cd "$r" && bash hack/changelog-check.sh "$base" HEAD) > "$tmp/out" 2>&1; rc=$?
  n=$((n+1))
  if { [ "$want" = pass ] && [ $rc = 0 ]; } || { [ "$want" = fail ] && [ $rc != 0 ]; }; then echo "ok   $d  [$(tail -1 "$tmp/out" | head -c 150)]"; else bad=$((bad+1)); echo "FAIL $d (rc=$rc)"; cat "$tmp/out"; fi
  git_ reset -q --hard "$base"; git_ clean -qfd
}
add_frag() { printf '%b' "$2" > "$r/changelog.d/$1.md"; }

try "no changelog change at all" pass
add_frag my-change '- a new bullet\n'; try "a new fragment" pass
printf '# Changelog\n\n## Unreleased\n\n- legacy bullet\n- sneaked in\n\n## 1.0.0\n\n- old entry\n' > "$r/CHANGELOG.md"; try "a bullet added to Unreleased" fail
printf '# Changelog\n\n## Unreleased\n\n- legacy bullet, reworded\n\n## 1.0.0\n\n- old entry\n' > "$r/CHANGELOG.md"; try "a bullet edited in Unreleased" fail
printf '# Changelog\n\n## Unreleased\n\n## 1.0.0\n\n- old entry\n' > "$r/CHANGELOG.md"; try "Unreleased emptied without a release" fail
printf '# Changelog\n\n## Unreleased\n\n- legacy bullet\n\n## 1.0.0\n\n- old entry, reworded\n' > "$r/CHANGELOG.md"; try "an older released section edited" pass
printf '# Changelog\n\n- legacy bullet\n\n## 1.0.0\n\n- old entry\n' > "$r/CHANGELOG.md"; try "the Unreleased heading removed" fail
add_frag Bad_Slug '- x\n'; try "a malformed fragment (bad name)" fail
add_frag oops 'prose\n'; try "a malformed fragment (not a bullet)" fail

# release assembly, done by the script: passes
add_frag f-one '### Fixed\n- one\n'; add_frag f-two '- two\n'
git_ add -A && git_ commit -q -m "fragments on main"; base="$(git -C "$r" rev-parse HEAD)"
( cd "$r" && bash hack/changelog-assemble.sh 3.0.0 > /dev/null ); try "release assembly by the script" pass
# the same assembly but hand-edited afterwards
( cd "$r" && bash hack/changelog-assemble.sh 3.0.0 > /dev/null ) && printf -- '- smuggled bullet\n' >> "$r/CHANGELOG.md"; try "release assembly with an extra hand-written line" fail
# assembled but a fragment kept
( cd "$r" && cp changelog.d/f-one.md /tmp/.cl-keep.$$ && bash hack/changelog-assemble.sh 3.0.0 > /dev/null && cp /tmp/.cl-keep.$$ changelog.d/f-one.md && rm -f /tmp/.cl-keep.$$ ); try "release assembly that leaves a fragment behind" fail
# a heading with the Unreleased text moved by hand (not the script's output)
printf '# Changelog\n\n## Unreleased\n\n## 3.0.0\n\n- two\n\n## 1.0.0\n\n- old entry\n' > "$r/CHANGELOG.md"; rm -f "$r"/changelog.d/f-*.md; try "hand-written version heading" fail
( cd "$r" && bash hack/changelog-assemble.sh 3.0.0 > /dev/null && printf '\n## 3.0.1\n\n- x\n' >> CHANGELOG.md ); try "assembly plus a second version heading" fail

# A CHANGELOG.md far larger than a pipe buffer, Unreleased first: the Unreleased reader must consume all of `git show`
# (an early exit from it made git die of SIGPIPE under pipefail on Linux, where the pipe holds 64 KB).
{ printf '# Changelog\n\n## Unreleased\n\n'; for v in $(seq 1 3000); do printf '## 1.%d.0\n\n- entry number %d, padded so that this file passes 200 KB by a wide margin\n\n' "$v" "$v"; done; } > "$r/CHANGELOG.md"
[ "$(wc -c < "$r/CHANGELOG.md")" -gt 200000 ] || { echo "FAIL the big CHANGELOG.md is under 200 KB"; bad=$((bad+1)); }
git_ add -A && git_ commit -q -m "big changelog on main"; base="$(git -C "$r" rev-parse HEAD)"
add_frag my-change '- a new bullet\n'; try "a CHANGELOG.md over 200 KB, a new fragment" pass
sed 's/^## Unreleased$/## Unreleased\n\n- sneaked in/' "$r/CHANGELOG.md" > "$tmp/big" && cp "$tmp/big" "$r/CHANGELOG.md"; try "a CHANGELOG.md over 200 KB, a bullet added to Unreleased" fail

echo "$((n-bad))/$n passed"; [ $bad = 0 ]
