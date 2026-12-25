#!/usr/bin/env bash
# READ ONLY. Lists the Secrets and ConfigMaps in the customers' host namespaces whose name is of the form the platform's syncer writes (<x>-x-<ns>-x-<platform>, or 52
# characters + hyphen + 10 hex) although the syncer did not write them (no vcluster.loft.sh/object-name annotation). Those are the objects templates/reserved-host-names.yaml
# would not have admitted. The syncer's own per-pod token Secrets (<pod>-sa-token-x-<ns>-x-<platform>) are listed apart.
# Exit 0 whatever it finds (it reports, it does not break anything); the last line is "reserved-host-names report: <n> unexpected object(s)".
# Needs: kubectl and jq, a kubeconfig that may list secrets and configmaps in the host namespaces. Names only: it never prints a value.
# Usage: tenant-admission/hack/reserved-host-names-report.sh [label-selector, default krateo.io/tenant=true]
set -uo pipefail
sel="${1:-krateo.io/tenant=true}"; n=0; T="$(mktemp)"
for ns in $(kubectl get ns -l "$sel" -o name | sed 's#namespace/##'); do
  for kind in secrets configmaps; do
    kubectl -n "$ns" get "$kind" -o json | jq -r --arg k "$kind" --arg ns "$ns" '
      .items[] | select((.metadata.annotations // {}) | has("vcluster.loft.sh/object-name") | not)
      | .metadata.name as $n
      | select(($n | test("-x-.+-x-[a-z0-9-]+$")) or (($n | length) == 63 and ($n | test("^.{52}-[0-9a-f]{10}$"))))
      | (if ($n | test("-sa-token-x-")) then "syncer token secret (expected)" else "UNEXPECTED" end) + "\t" + $ns + "\t" + $k + "\t" + $n' 
  done
done | sort | tee "$T" 
n=$(grep -c '^UNEXPECTED' "$T" || true); rm -f "$T"
echo "reserved-host-names report: $n unexpected object(s)"
