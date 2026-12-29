#!/usr/bin/env bash
# The list in release.yaml (job packages-are-our-charts) names exactly the charts of this repository that the release publishes: every
# top-level directory with a Chart.yaml. The release compares that list with what it built only after the push, so a chart missing from
# it is found here, in the pull request.
# Usage: hack/check-release-list.sh [--self-test]   (run from the repository root)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

check() { # <root>
  local listed found
  listed="$(sed -n 's/^ *charts="\([^"]*\)"$/\1/p' "$1/.github/workflows/release.yaml" | tr ' ' '\n' | sed '/^$/d')"
  found="$(for f in "$1"/*/Chart.yaml; do sed -n 's/^name: *//p' "$f" | tr -d '"' | sed -n 1p; done | LC_ALL=C sort)"
  if [ -z "$listed" ] || [ -z "$found" ]; then echo "::error::release list: nothing read (list or charts empty)"; return 1; fi
  if [ "$listed" != "$found" ]; then
    echo "::error::release.yaml, packages-are-our-charts: the list is not the sorted set of this repository's charts (< list, > charts)"
    diff <(echo "$listed") <(echo "$found") || true
    return 1
  fi
  echo "release list: $(wc -l <<< "$found" | tr -d ' ') charts, all named"
}

if [ "${1:-}" = --self-test ]; then
  t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
  mkdir -p "$t/.github/workflows" "$t/a" "$t/b"; echo 'name: a' > "$t/a/Chart.yaml"; echo 'name: b' > "$t/b/Chart.yaml"
  plant() { printf '          charts="%s"\n' "$1" > "$t/.github/workflows/release.yaml"; }
  plant "a b"; check "$t" > /dev/null || { echo "::error::self-test: a complete list was refused"; exit 1; }
  for bad in "a" "a b c" "b a" ""; do
    plant "$bad"; if check "$t" > /dev/null; then echo "::error::self-test: the list '$bad' was accepted"; exit 1; fi
  done
  echo "self-test: a complete list passes; a missing, an extra, an unsorted and an empty one are refused"; exit 0
fi
check "$here"
