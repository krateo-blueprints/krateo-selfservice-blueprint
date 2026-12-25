#!/usr/bin/env bash
# The PostgreSQL image the chart's preview and its CI scripts use has ONE copy: chart/files/postgres-image.preview. The render preview
# (chart/templates/_helpers.tpl), hack/gen-chart-ci.sh and hack/check-owner-membership-off-identical.sh read that file; the test mocks
# of platform ConfigMaps cannot read a file, so they carry the same text. This fails when the file is not one well-formed image
# (name:tag@sha256:<64 hex>) or when any PostgreSQL image with a digest under chart/ (the platform chart and its tests) differs; other components keep their own from it.
# Usage: hack/check-postgres-image-single.sh [--self-test]     Run from the repository root.
set -euo pipefail
REF='ghcr\.io/cloudnative-pg/postgresql:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}'
check() { # check <repo root>
  local f="$1/chart/files/postgres-image.preview" want n
  [ "$(wc -l < "$f" | tr -d ' ')" = 1 ] || { echo "::error::$f must hold exactly one line"; return 1; }
  want="$(tr -d '\n' < "$f")"
  grep -Eqx "$REF" <<<"$want" || { echo "::error::$f is not a ghcr.io/cloudnative-pg/postgresql image with a tag and a digest"; return 1; }
  n=0
  while IFS= read -r hit; do
    [ "$hit" = "$want" ] || { echo "::error::a PostgreSQL image differs from chart/files/postgres-image.preview: $hit"; return 1; }
    n=$((n+1))
  done < <(grep -rhoE "$REF" "$1/chart" 2>/dev/null || true)
  [ "$n" -ge 3 ] || { echo "::error::found only $n copies of the image: the search is blind"; return 1; }
  echo "postgres image: one value, $n copies, all equal to chart/files/postgres-image.preview"
}
if [ "${1:-}" = --self-test ]; then
  t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
  mkdir -p "$t/chart/files" "$t/chart/x"
  img="ghcr.io/cloudnative-pg/postgresql:17.12-system-bookworm@sha256:$(printf 'a%.0s' $(seq 64))"
  echo "$img" > "$t/chart/files/postgres-image.preview"; printf 'a: %s\nb: %s\n' "$img" "$img" > "$t/chart/x/f.yaml"
  check "$t" >/dev/null || { echo "FAIL self-test: equal copies refused"; exit 1; }
  printf 'c: ghcr.io/cloudnative-pg/postgresql:17.9-system-trixie@sha256:%s\n' "$(printf 'b%.0s' $(seq 64))" > "$t/chart/x/g.yaml"
  if check "$t" >/dev/null 2>&1; then echo "FAIL self-test: a differing copy passed"; exit 1; fi
  rm "$t/chart/x/g.yaml"; echo "no digest here" > "$t/chart/x/h.yaml"; printf 'junk\n' > "$t/chart/files/postgres-image.preview"
  if check "$t" >/dev/null 2>&1; then echo "FAIL self-test: a malformed file passed"; exit 1; fi
  echo "self-test ok"; exit 0
fi
check "$PWD"
