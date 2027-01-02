#!/usr/bin/env bash
# Finds a forgotten platform namespace BEFORE a customer does.
# In a customer platform every namespace that is not one of the platform's own (tenantIsolation.tenantPolicy.platformNamespaces) is treated
# as a TENANT by the tenancy host rules, and so is cut off from the platform. A namespace is a real tenant only if ALL its host pods carry the
# label the syncer copies from the virtual namespace (krateo.io/tenant=true, written by tenant-onboarding), never because of its NAME.
# This lists the namespaces of a RUNNING customer platform (the label vcluster.loft.sh/namespace of the pods the syncer made in its host
# namespace) that are on neither list nor tenants, prints their names and exits 1. Exit 0: none. Exit 2: could not read.
#   check-platform-namespaces.sh [--json] <host-namespace> [kubeconfig]
# --json prints one line {"ok":bool,"unknown":[...]} on stdout instead of the text (same exit codes; on exit 2 also "error":"...").
# The host key of the copied label contains the platform's name and is cut and hashed above 63 characters, so it is NOT computed here: the
# chart computes it and writes it as the annotation krateo.io/mark-label-key (and -value) on the rule <instance>-tenant-isolation-tenants,
# which this script reads. No annotation = no namespace is recognised as a tenant = everything off the list shows as unknown (reported as unknown,
# never as fine). TENANT_LABEL_KEY / TENANT_LABEL_VALUE override it.
# The list: PLATFORM_NAMESPACES (space separated) or, by default, the one in chart/values.yaml plus the incident-provider namespaces.
# The same check as a CONDITION of the composition: status.tenantIsolation (selfservice-status, fix-condition.diff).
set -u
export LC_ALL=C
json=0
args=()
for a in "$@"; do case "$a" in --json) json=1 ;; *) args+=("$a") ;; esac; done
host_ns="${args[0]:?usage: $0 [--json] <host-namespace> [kubeconfig]}"
kc=(); [ -n "${args[1]:-}" ] && kc=(--kubeconfig "${args[1]}")
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { # message  (exit 2)
  if [ "$json" = 1 ]; then jq -cn --arg e "$1" '{ok:false,unknown:[],error:$e}'; else echo "$1" >&2; fi
  exit 2
}
if [ -z "${PLATFORM_NAMESPACES:-}" ]; then
  # the chart's list, plus the two incident-provider namespaces the chart adds at render (_tenant_isolation.tpl, helper incidentNamespaces)
  PLATFORM_NAMESPACES="$(awk '/^  tenantPolicy:/{f=1} f&&/^    platformNamespaces:/{g=1;next} g&&/^      - /{print $2;next} g{exit}' "$here/../chart/values.yaml" | tr '\n' ' ') $(awk '/define "selfservice-krateo.incidentNamespaces"/{f=1;next} f&&/^(checks|records): /{print $2;next} f&&/^\{\{- end/{exit}' "$here/../chart/templates/_tenant_isolation.tpl" | tr '\n' ' ')"
fi
[ -n "$PLATFORM_NAMESPACES" ] || fail "no list of platform namespaces (set PLATFORM_NAMESPACES)"
out="$(kubectl "${kc[@]}" -n "$host_ns" get pods -o json 2>&1)" || fail "cannot read the pods of $host_ns: $out"
key="${TENANT_LABEL_KEY:-}"; val="${TENANT_LABEL_VALUE:-true}"
if [ -z "$key" ]; then
  pol="$(kubectl "${kc[@]}" -n "$host_ns" get networkpolicy -o json 2>&1)" || fail "cannot read the network policies of $host_ns: $pol"
  key="$(printf '%s' "$pol" | jq -r '[.items[] | select(.metadata.name | endswith("-tenant-isolation-tenants")) | .metadata.annotations["krateo.io/mark-label-key"] // empty][0] // empty')"
  v="$(printf '%s' "$pol" | jq -r '[.items[] | select(.metadata.name | endswith("-tenant-isolation-tenants")) | .metadata.annotations["krateo.io/mark-label-value"] // empty][0] // empty')"
  [ -n "$v" ] && val="$v"
  # the rule holds the list that counts: with the service desk's namespace and the ones child-tenancy-own-namespaces names
  PLATFORM_NAMESPACES="$PLATFORM_NAMESPACES $(printf '%s' "$pol" | jq -r '[.items[] | select(.metadata.name | endswith("-tenant-isolation-tenants")) | .spec.podSelector.matchExpressions[]? | select(.key == "vcluster.loft.sh/namespace" and .operator == "NotIn") | .values[]] | join(" ")')"
  printf '%s' "$pol" | jq -r '.items[] | select(.metadata.name | endswith("-tenant-isolation-tenants")) | .metadata.annotations // {}
    | (.["krateo.io/separation-ignored-namespaces"] // empty | "note: not used in child-tenancy-own-namespaces: " + .),
      (.["krateo.io/separation-unreadable-namespaces"] // empty | "note: entries of child-tenancy-own-namespaces that cannot be read: " + .)' >&2
fi
# the namespaces with at least one pod, and the ones whose pods ALL carry key=val (a pod that sets the key itself does not make its namespace a tenant)
names="$(printf '%s' "$out" | jq -r --arg k "$key" --arg v "$val" '
  [.items[] | select(.metadata.labels["vcluster.loft.sh/namespace"] != null)] | group_by(.metadata.labels["vcluster.loft.sh/namespace"])
  | .[] | {ns: .[0].metadata.labels["vcluster.loft.sh/namespace"], tenant: ($k != "" and all(.[]; .metadata.labels[$k] == $v))}
  | select(.tenant | not) | .ns' | sort -u)" || fail "cannot parse the pods of $host_ns"
bad=()
for n in $names; do
  case " $PLATFORM_NAMESPACES " in *" $n "*) continue ;; esac
  bad+=("$n")
done
if [ "${#bad[@]}" -gt 0 ]; then
  [ -z "$key" ] && echo "note: no tenant-label annotation on the host rule: no namespace can be recognised as a tenant" >&2
  if [ "$json" = 1 ]; then printf '%s\n' "${bad[@]}" | jq -cRn '{ok:false,unknown:[inputs]}'
  else echo "namespaces of the customer platform in $host_ns that are neither on the list nor tenants (all pods carry the tenant label): ${bad[*]}" >&2; printf '%s\n' "${bad[@]}"; fi
  exit 1
fi
if [ "$json" = 1 ]; then echo '{"ok":true,"unknown":[]}'; else echo "ok: every namespace of the customer platform in $host_ns is on the list or a tenant"; fi
exit 0
