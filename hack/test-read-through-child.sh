#!/usr/bin/env bash
# Self-test of hack/lib-read-through-child.sh with a stubbed kubectl (C): a connection error is retried, a different value
# fails at once with no retry, a connection error that never clears gives "could not read", another error fails at once.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
sha() { sha256sum | cut -d' ' -f1; }
die() { echo "DIE: $1" > "$work/die"; exit 99; }
. "$here/lib-read-through-child.sh"
READ_RETRY_SLEEP=0; fails=0; echo 0 > "$work/calls"
expect() { if [ "$2" != "$3" ]; then echo "FAIL: $1: got '$2', want '$3'"; fails=$((fails + 1)); else echo "ok: $1"; fi; }
want="$(printf %s key | sha)"

# 1. the first two reads cannot connect, the third works: the hash comes back after 3 calls
C() { n=$(( $(cat "$work/calls") + 1 )); echo $n > "$work/calls"; if [ "$n" -le 2 ]; then echo 'Unable to connect to the server: dial tcp 10.96.0.1:443: i/o timeout' >&2; return 1; fi; printf %s key; }
echo 0 > "$work/calls"; out=$(read_hash a x 2>/dev/null); expect "connection error then success: hash" "$out" "$want"
echo 0 > "$work/calls"; read_hash a x >/dev/null 2>&1; expect "connection error then success: 3 calls" "$(cat "$work/calls")" 3

# 2. a different value is returned at once: one call, the caller sees a different hash
C() { n=$(( $(cat "$work/calls") + 1 )); echo $n > "$work/calls"; printf %s other; }
echo 0 > "$work/calls"; out=$(read_hash b x 2>/dev/null); expect "different value: one call" "$(cat "$work/calls")" 1
[ "$out" != "$want" ] && expect "different value: different hash" 1 1 || expect "different value: different hash" "$out" "not $want"

# 3. a connection error that never clears: gives up with "could not read"
C() { n=$(( $(cat "$work/calls") + 1 )); echo $n > "$work/calls"; echo 'Unable to connect to the server: dial tcp 10.96.0.1:443: i/o timeout' >&2; return 1; }
rm -f "$work/die"; ( READ_RETRY_SECONDS=6 READ_RETRY_SLEEP=2 read_hash c x >/dev/null 2>&1 ); rc=$?
expect "never connects: dies" "$rc" 99; expect "never connects: says could not read" "$(grep -c 'could not read c' "$work/die")" 1

# 3b. each attempt itself takes longer than the pause (a connection timeout): the limit is real time, so with a 3 s limit and
# 2 s attempts there are at most 2 attempts, not limit/pause
C() { n=$(( $(cat "$work/calls") + 1 )); echo $n > "$work/calls"; sleep 2; echo 'Unable to connect to the server: dial tcp 10.96.0.1:443: i/o timeout' >&2; return 1; }
echo 0 > "$work/calls"; rm -f "$work/die"; s0=$SECONDS; ( READ_RETRY_SECONDS=3 READ_RETRY_SLEEP=1 read_hash e x >/dev/null 2>&1 ); rc=$?; el=$((SECONDS - s0))
expect "slow attempts: dies" "$rc" 99; expect "slow attempts: at most 2 attempts" "$([ "$(cat "$work/calls")" -le 2 ] && echo yes)" yes
expect "slow attempts: stops within the limit plus one attempt" "$([ "$el" -le 6 ] && echo yes)" yes

# 4. another error is not retried
C() { n=$(( $(cat "$work/calls") + 1 )); echo $n > "$work/calls"; echo 'error: unable to upgrade connection: container not found' >&2; return 1; }
echo 0 > "$work/calls"; rm -f "$work/die"; ( read_hash d x >/dev/null 2>&1 ); rc=$?
expect "other error: dies" "$rc" 99; expect "other error: one call" "$(cat "$work/calls")" 1
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
