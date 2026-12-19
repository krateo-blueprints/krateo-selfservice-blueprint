#!/usr/bin/env bash
# Pull-request gate for the changelog rule (CONTRIBUTING.md, changelog.d/README.md).
#
#   hack/changelog-check.sh BASE_REF [HEAD_REF]      HEAD_REF defaults to HEAD; both are read as git objects.
#
# 1. Every fragment in changelog.d/ at HEAD_REF is well formed (hack/changelog-assemble.sh --check).
# 2. The "## Unreleased" section of CHANGELOG.md is byte-identical at BASE_REF and HEAD_REF. A pull request records its entry
#    as a new changelog.d/<slug>.md and never edits that section: that edit is the one every other open pull request conflicts with.
# 3. The only exception is a release-assembly pull request, and it is recognised by what it contains, not by its title: HEAD's
#    CHANGELOG.md must be byte-for-byte what `hack/changelog-assemble.sh X.Y.Z` produces from BASE_REF's CHANGELOG.md and
#    changelog.d/, for the one new "## X.Y.Z" heading, and changelog.d/ at HEAD_REF holds no fragment. Any other difference fails.
# Run `hack/changelog-check.sh --self-test` for the planted cases (hack/test-changelog-check.sh).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "${1:-}" = "--self-test" ] && exec bash "$here/test-changelog-check.sh"
base="${1:?usage: changelog-check.sh BASE_REF [HEAD_REF]}"; head="${2:-HEAD}"
assemble="$here/changelog-assemble.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail() { echo "::error::changelog: $*" >&2; exit 1; }

# unreleased REF: the body of the Unreleased section as written at REF ("" if the file is absent)
unreleased() {
  git show "$1:CHANGELOG.md" 2>/dev/null | awk '
    # Never `exit` early: it would close the pipe while git is still writing a large file, and the SIGPIPE of git
    # (status 141) would fail this pipeline under pipefail. Read the whole input; `done` only stops printing.
    /^## / { if (inside) done = 1; if (!done && $0 ~ /^## Unreleased[ \t]*$/) { inside = 1; found = 1; next } }
    inside && !done { print }
    END { if (!found) exit 3 }'
}
export_tree() { # REF DIR: CHANGELOG.md and changelog.d/ of REF
  mkdir -p "$2"
  git show "$1:CHANGELOG.md" > "$2/CHANGELOG.md" 2>/dev/null || fail "CHANGELOG.md is missing at $1"
  git ls-tree -r --name-only "$1" -- changelog.d | while IFS= read -r f; do mkdir -p "$2/changelog.d"; git show "$1:$f" > "$2/$f"; done
  mkdir -p "$2/changelog.d"
}

export_tree "$head" "$tmp/head"
bash "$assemble" --check --dir "$tmp/head/changelog.d" || fail "a fragment in changelog.d/ is malformed"

unreleased "$base" > "$tmp/base.unreleased" || fail "no '## Unreleased' heading in CHANGELOG.md at $base"
unreleased "$head" > "$tmp/head.unreleased" || fail "no '## Unreleased' heading in CHANGELOG.md at $head; the heading must stay"
if cmp -s "$tmp/base.unreleased" "$tmp/head.unreleased"; then
  echo "changelog: the Unreleased section is untouched"; exit 0
fi

# The Unreleased section changed: acceptable only as a release assembly.
grep -E '^## [0-9]+\.[0-9]+\.[0-9]+[ \t]*$' <(git show "$base:CHANGELOG.md") | sed 's/[ \t]*$//' | sort > "$tmp/base.versions" || true
grep -E '^## [0-9]+\.[0-9]+\.[0-9]+[ \t]*$' "$tmp/head/CHANGELOG.md" | sed 's/[ \t]*$//' | sort > "$tmp/head.versions" || true
new="$(comm -13 "$tmp/base.versions" "$tmp/head.versions")"
how="This pull request edits the '## Unreleased' section of CHANGELOG.md. Do not: add a file changelog.d/<slug>.md with your bullet instead (see changelog.d/README.md)."
[ -n "$new" ] || fail "$how"
[ "$(printf '%s\n' "$new" | wc -l | tr -d ' ')" = 1 ] || fail "$how (it adds several version headings, so it is not a release assembly)"
version="${new#\#\# }"
left="$(find "$tmp/head/changelog.d" -type f ! -name README.md)"
[ -z "$left" ] || fail "$how (it adds the heading '## $version' but changelog.d/ still holds fragments, so it is not a complete release assembly)"
export_tree "$base" "$tmp/expect"
bash "$assemble" "$version" --dir "$tmp/expect/changelog.d" --changelog "$tmp/expect/CHANGELOG.md" > /dev/null \
  || fail "$how (the base cannot be assembled as $version)"
cmp -s "$tmp/expect/CHANGELOG.md" "$tmp/head/CHANGELOG.md" \
  || { diff -u "$tmp/expect/CHANGELOG.md" "$tmp/head/CHANGELOG.md" > "$tmp/diff.txt" || true; head -40 "$tmp/diff.txt" >&2
       fail "$how (the heading '## $version' is there, but CHANGELOG.md is not what hack/changelog-assemble.sh $version produces from the base; rebase, re-run it, and commit its output unedited)"; }
echo "changelog: release assembly for $version matches the script's output"
