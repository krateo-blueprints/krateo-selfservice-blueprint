#!/usr/bin/env bash
# Every script that installs Kyverno must wait until Kyverno SERVES before it applies a policy or a chart: it calls
# hack/wait-kyverno-ready.sh, or it has its own readiness gate (kyverno_ready, or a webhook probe: policy_probe / policy_ready).
# `helm install --wait` returns before the webhook answers; a policy applied then fails with "connection refused" on
# validate-policy.kyverno.svc.
#
# Usage: hack/check-kyverno-wait.sh [--self-test]
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
install_re='(helm|\bH|\bh)[^#]*install kyverno '
gate_re='wait-kyverno-ready\.sh|kyverno_ready|policy_probe|policy_ready'

check_dir() {  # check_dir DIR: prints each script that installs Kyverno without a gate; returns 1 when there is one
  local dir="$1" f bad=0 n=0
  while IFS= read -r f; do
    grep -Eq "$install_re" "$f" || continue
    n=$((n + 1))
    grep -Eq "$gate_re" "$f" || { echo "::error file=${f#$dir/}::installs Kyverno and does not wait for it to serve: call hack/wait-kyverno-ready.sh right after the install"; bad=1; }
  done < <(find "$dir" -name '*.sh' -not -path '*/.git/*' -not -name 'check-kyverno-wait.sh' | sort)
  [ "$n" -gt 0 ] || { echo "::error::no script installs Kyverno: the check found nothing, so it checks nothing"; return 1; }
  return $bad
}

if [ "${1:-}" = "--self-test" ]; then
  d="$(mktemp -d)"; trap 'rm -rf "$d"' EXIT
  printf 'h upgrade --install kyverno x\nbash hack/wait-kyverno-ready.sh kubectl\n' > "$d/good.sh"
  check_dir "$d" >/dev/null || { echo "self-test: a gated installer was refused"; exit 1; }
  printf 'h upgrade --install kyverno x\nkubectl apply -f policy.yaml\n' > "$d/bad.sh"
  if check_dir "$d" >/dev/null 2>&1; then echo "self-test: an ungated installer was accepted"; exit 1; fi
  rm -f "$d/good.sh" "$d/bad.sh"; printf 'echo hi\n' > "$d/none.sh"
  if check_dir "$d" >/dev/null 2>&1; then echo "self-test: a tree with no installer was accepted"; exit 1; fi
  echo "check-kyverno-wait self-test ok"; exit 0
fi
check_dir "$root"
echo "every script that installs Kyverno waits for it to serve"
