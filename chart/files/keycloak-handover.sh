#!/bin/bash
# Hand a child's live Keycloak stack from the profile's init-helm releases to the child installer's `keycloak` feature
# (docs/child-keycloak-one-source.md). Runs INSIDE the child, once, as a Job the chart seeds only when childKrateo.keycloak.source is
# `installer`; every step is idempotent, so a retried or re-applied Job converges.
#
# What it does NOT do: it never touches the Keycloak composition, the Keycloak or Cluster custom resources, a PVC of the database, or a
# CRD's contents. The data stays where it is; only the ownership of the objects around it moves. Nothing here changes a byte of the
# database: the Keycloak server runs the schema migration only when the installer's releases later start the new server.
#
# MODE=handover (default)
#   1. a healthy Cluster is required (a child that never had one has nothing to move: the marker is written and the Job ends);
#   2. a logical dump of the database to the dump volume (kept: it is the rollback after the schema migration);
#   2b. with TARGET_IMAGE (the platform's PostgreSQL image, key postgres-image): it must be of the SAME MAJOR version as the image the
#      Cluster runs and the SAME OR A NEWER patch; older, another major version, or an unreadable version stops the Job with exit 1
#      before anything moves (a render cannot prove this: it needs the running cluster);
#   3. spec.imageName of the Cluster is pinned to the image it runs now, so the new operator cannot pick a different PostgreSQL major;
#   4. every CloudNativePG CRD must carry helm.sh/resource-policy=keep (else the next step would delete every Cluster: refused);
#   5. the old operator releases are uninstalled (CRDs stay: CNPG's by `keep`, Keycloak's because crds/ is not part of a release);
#   6. the CRDs are re-stamped with the Helm ownership of the releases the installer creates. THIS IS THE BARRIER: Helm refuses to
#      install a release whose CRDs belong to another one, so the installer's new releases cannot start before this step, whatever
#      their timing.
# MODE=revert (only before the new Keycloak server has started): stamps the CloudNativePG CRDs back to the profile's release, so the
#   profile's init-helm entries can install again. Refused once the Keycloak server runs a 26.7 or later image: the database is
#   migrated, and the way back is the dump.
#
# Env: TARGET_IMAGE (optional, see 2b), NS, CLUSTER, OLD_CNPG, NEW_CNPG, OLD_KC_OPERATOR, NEW_KC_OPERATOR, MODE, DUMP_DIR, STS (Keycloak StatefulSet name).
set -euo pipefail
: "${NS:?}" "${CLUSTER:?}" "${OLD_CNPG:?}" "${NEW_CNPG:?}" "${OLD_KC_OPERATOR:?}" "${NEW_KC_OPERATOR:?}" "${DUMP_DIR:?}" "${STS:?}"
MODE="${MODE:-handover}"
say() { echo "keycloak-handover: $*"; }
# pg_check <running image> <target image>: 0 when the target is the same major version, the same or a newer patch (PostgreSQL 10 and
# later: version = <major>.<minor>, read from the tag; the digest is ignored) and, when both tags name an OS variant, the same one; 1 with a sentence otherwise.
pg_check() {
  local run="$1" tgt="$2" rt tt rma rmi tma tmi
  rt="${run%@*}"; rt="${rt##*:}"; tt="${tgt%@*}"; tt="${tt##*:}"
  if [[ ! "$rt" =~ ^([0-9]+)\.([0-9]+) ]]; then say "cannot read the PostgreSQL version from the running image '$run': not moving anything"; return 1; fi
  rma="${BASH_REMATCH[1]}"; rmi="${BASH_REMATCH[2]}"
  if [[ ! "$tt" =~ ^([0-9]+)\.([0-9]+) ]]; then say "cannot read the PostgreSQL version from the platform's image '$tgt' (key postgres-image): not moving anything"; return 1; fi
  tma="${BASH_REMATCH[1]}"; tmi="${BASH_REMATCH[2]}"
  if [ "$tma" != "$rma" ]; then say "the platform's image is PostgreSQL $tma, the database runs $rma: set postgres-image to the image the database runs or a newer patch of $rma"; return 1; fi
  if [ "$((10#$tmi))" -lt "$((10#$rmi))" ]; then say "the platform's image is PostgreSQL $tma.$tmi, older than the $rma.$rmi the database runs: set postgres-image to $rma.$rmi or a newer patch"; return 1; fi
  # the OS variant (bookworm, trixie, ...): another one can change text sorting and damage indexes, so it is a step to take on purpose
  local rv="" tv=""
  [[ "$rt" =~ ^[0-9]+\.[0-9]+(-(system|standard|minimal))?-([a-z][a-z0-9]*)$ ]] && rv="${BASH_REMATCH[3]}"
  [[ "$tt" =~ ^[0-9]+\.[0-9]+(-(system|standard|minimal))?-([a-z][a-z0-9]*)$ ]] && tv="${BASH_REMATCH[3]}"
  if [ -n "$rv" ] && [ -n "$tv" ] && [ "$rv" != "$tv" ]; then
    say "the platform's image is built on $tv, the database runs an image built on $rv: set postgres-image to the image of the same variant ($rv)"; return 1
  fi
  if [ -z "$rv" ] && [ -z "$tv" ]; then say "OS variant of neither image known, not compared"
  elif [ -z "$rv" ]; then say "OS variant of the running image unknown, not compared"
  elif [ -z "$tv" ]; then say "OS variant of the target image unknown, not compared"; fi
  say "PostgreSQL image accepted: $tma.$tmi against the running $rma.$rmi"
}
# PG_CHECK_ONLY=1: only the comparison of RUNNING_IMAGE with TARGET_IMAGE, no cluster (hack/check-handover-image.sh).
if [ "${PG_CHECK_ONLY:-}" = 1 ]; then pg_check "${RUNNING_IMAGE:?}" "${TARGET_IMAGE:?}"; exit $?; fi
CNPG_CRDS="$(kubectl get crd -o json | jq -r '.items[].metadata.name | select(endswith(".postgresql.cnpg.io"))')"
KC_CRDS="keycloaks.k8s.keycloak.org keycloakrealmimports.k8s.keycloak.org"

stamp() { # stamp <release> <crd...>: the Helm ownership of <release> in $NS
  local rel="$1"; shift
  local c
  for c in "$@"; do
    kubectl get crd "$c" >/dev/null 2>&1 || continue
    kubectl patch crd "$c" --type merge -p "$(jq -nc --arg r "$rel" --arg n "$NS" \
      '{metadata: {labels: {"app.kubernetes.io/managed-by": "Helm"}, annotations: {"meta.helm.sh/release-name": $r, "meta.helm.sh/release-namespace": $n}}}')" >/dev/null
    say "CRD $c is owned by release $rel"
  done
}
released() { helm status "$1" -n "$NS" >/dev/null 2>&1; }

if [ "$MODE" = revert ]; then
  img="$(kubectl get statefulset "$STS" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  case "$img" in
    *":26.6."*|"") ;;
    *) say "the Keycloak server runs $img: its schema is migrated and there is no way back through ownership; restore the dump in $DUMP_DIR instead"; exit 1 ;;
  esac
  # shellcheck disable=SC2086
  stamp "$OLD_CNPG" $CNPG_CRDS
  kubectl delete configmap keycloak-handover -n "$NS" --ignore-not-found >/dev/null
  say "reverted: the profile's releases can install again"
  exit 0
fi

[ "$MODE" = handover ] || { say "MODE must be handover or revert"; exit 2; }
if kubectl get configmap keycloak-handover -n "$NS" >/dev/null 2>&1; then say "already handed over"; exit 0; fi

if ! kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" >/dev/null 2>&1; then
  if released "$OLD_CNPG" || released "$OLD_KC_OPERATOR"; then
    say "no Cluster $CLUSTER, but the profile's operator releases exist: not a state this Job knows how to move"; exit 1
  fi
  say "no Cluster $CLUSTER and no profile release: a fresh child, nothing to hand over"
  kubectl create configmap keycloak-handover -n "$NS" --from-literal=result=fresh --from-literal=at="$(date -u +%FT%TZ)" >/dev/null
  exit 0
fi

# 1. healthy
for _ in $(seq 1 60); do
  phase="$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.status.phase}')"
  [ "$phase" = "Cluster in healthy state" ] && break
  sleep 5
done
[ "$phase" = "Cluster in healthy state" ] || { say "Cluster $CLUSTER is '$phase', not healthy: not moving anything"; exit 1; }
uid="$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.metadata.uid}')"

# 2b. the platform's PostgreSQL image against the one the database runs
if [ -n "${TARGET_IMAGE:-}" ]; then
  running="$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.spec.imageName}')"
  [ -n "$running" ] || running="$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.status.image}')"
  [ -n "$running" ] || { say "the Cluster reports no image"; exit 1; }
  pg_check "$running" "$TARGET_IMAGE" || exit 1
fi

# 2. the dump
primary="$(kubectl get pod -n "$NS" -l "cnpg.io/cluster=$CLUSTER,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}')"
dump="$DUMP_DIR/$CLUSTER-$uid.dump"
if [ ! -s "$dump.sha256" ]; then
  kubectl exec -n "$NS" "$primary" -c postgres -- pg_dump -U postgres -d keycloak -Fc > "$dump.tmp"
  [ -s "$dump.tmp" ] || { say "the dump is empty"; exit 1; }
  kubectl exec -i -n "$NS" "$primary" -c postgres -- pg_restore -l < "$dump.tmp" > /dev/null || { say "the dump does not list"; exit 1; }
  mv "$dump.tmp" "$dump"
  sha256sum "$dump" > "$dump.sha256"
fi
say "dump $(wc -c < "$dump") bytes, $(cut -d' ' -f1 "$dump.sha256")"

# 3. pin the image the Cluster runs now
if [ -z "$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.spec.imageName}')" ]; then
  image="$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.status.image}')"
  [ -n "$image" ] || { say "the Cluster reports no image"; exit 1; }
  kubectl patch cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" --type merge -p "$(jq -nc --arg i "$image" '{spec: {imageName: $i}}')" >/dev/null
  say "spec.imageName pinned to $image"
fi

# 4. never uninstall while a CRD would go with the release
for c in $CNPG_CRDS; do
  [ "$(kubectl get crd "$c" -o jsonpath='{.metadata.annotations.helm\.sh/resource-policy}')" = keep ] \
    || { say "CRD $c lacks helm.sh/resource-policy=keep: uninstalling $OLD_CNPG would delete every Cluster"; exit 1; }
done

# 5. retire the profile's operator releases
for r in "$OLD_CNPG" "$OLD_KC_OPERATOR"; do
  if released "$r"; then helm uninstall "$r" -n "$NS" >/dev/null && say "release $r uninstalled"; else say "release $r is not there"; fi
done
kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.metadata.uid}' | grep -qx "$uid" \
  || { say "the Cluster is gone or replaced"; exit 1; }

# 6. the barrier
# shellcheck disable=SC2086
stamp "$NEW_CNPG" $CNPG_CRDS
# shellcheck disable=SC2086
stamp "$NEW_KC_OPERATOR" $KC_CRDS

kubectl create configmap keycloak-handover -n "$NS" --from-literal=result=moved --from-literal=clusterUid="$uid" \
  --from-literal=dumpSha256="$(cut -d' ' -f1 "$dump.sha256")" --from-literal=at="$(date -u +%FT%TZ)" >/dev/null
say "done"
