#!/usr/bin/env bash
# The PostgreSQL image rule of the Keycloak handover (chart/files/keycloak-handover.sh, step 2b): the platform's image must be the same
# major version as the one the database runs and the same or a newer patch. Runs the script's own comparison (PG_CHECK_ONLY=1), no
# cluster. Planted controls first: a comparison that accepts everything or refuses everything fails here.
set -uo pipefail
S=chart/files/keycloak-handover.sh
D=@sha256:0000000000000000000000000000000000000000000000000000000000000000
R=ghcr.io/cloudnative-pg/postgresql
fails=0
case_() { # case_ <expect 0|1> <running> <target> <what>
  PG_CHECK_ONLY=1 RUNNING_IMAGE="$2" TARGET_IMAGE="$3" NS=x CLUSTER=x OLD_CNPG=x NEW_CNPG=x OLD_KC_OPERATOR=x NEW_KC_OPERATOR=x DUMP_DIR=x STS=x bash "$S" >/dev/null 2>&1
  local rc=$?
  if [ "$rc" = "$1" ]; then echo "PASS  $4"; else echo "FAIL  $4 (exit $rc, expected $1)"; fails=$((fails+1)); fi
}
case_ 0 "$R:17.12-system-bookworm$D" "$R:17.12-system-bookworm$D" "same image"
case_ 0 "$R:17.9-system-bookworm$D" "$R:17.12-system-bookworm$D" "newer patch of the same major, same OS variant"
case_ 1 "$R:17.9-system-trixie$D" "$R:17.12-system-bookworm$D" "another OS variant (trixie to bookworm), newer patch"
case_ 1 "$R:17.12-system-bookworm$D" "$R:17.12-system-trixie$D" "another OS variant, same patch"
case_ 0 "$R:17.5$D" "$R:17.12-system-bookworm$D" "running tag names no variant: let through"
case_ 0 "$R:17.12-system-bookworm" "$R:17.12-system-bookworm$D" "running image without digest"
case_ 1 "$R:17.12-system-bookworm$D" "$R:17.9-system-bookworm$D" "older patch"
case_ 1 "$R:17.12-system-bookworm$D" "$R:18.1-system-bookworm$D" "another major version (newer)"
case_ 1 "$R:17.12-system-bookworm$D" "$R:16.9-system-bookworm$D" "another major version (older)"
case_ 1 "$R:latest$D" "$R:17.12-system-bookworm$D" "running version unreadable"
case_ 1 "$R:17.12-system-bookworm$D" "$R:latest$D" "platform version unreadable"
case_ 0 "localhost:5000/pg/postgresql:17.2$D" "localhost:5000/pg/postgresql:17.10$D" "registry with a port, 2 then 10 (numeric, not text order)"
logline_() { # logline_ <running> <target> <text that must be in the output> <what>
  local out; out=$(PG_CHECK_ONLY=1 RUNNING_IMAGE="$1" TARGET_IMAGE="$2" NS=x CLUSTER=x OLD_CNPG=x NEW_CNPG=x OLD_KC_OPERATOR=x NEW_KC_OPERATOR=x DUMP_DIR=x STS=x bash "$S" 2>&1)
  if printf '%s' "$out" | grep -q "$3"; then echo "PASS  $4"; else echo "FAIL  $4 (output: $out)"; fails=$((fails+1)); fi
}
logline_ "$R:17.5$D" "$R:17.12-system-bookworm$D" "OS variant of the running image unknown, not compared" "log line: only the running tag names none"
logline_ "$R:17.12-system-bookworm$D" "$R:17.13$D" "OS variant of the target image unknown, not compared" "log line: only the target tag names none"
logline_ "$R:17.5$D" "$R:17.13$D" "OS variant of neither image known, not compared" "log line: neither tag names one"
echo "== handover image rule: $fails failing"
exit "$fails"
