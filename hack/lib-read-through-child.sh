# Reads a value through the child's API and hashes it, telling "could not connect" from "a different value".
# Sourced by kind-llm-key-upgrade.sh (and its self-test). Needs C (kubectl through the child), sha, die, and a writable $work.
#
#   read_hash <label> <C arguments...>     prints the sha256 of what the command printed
#
# - the command succeeds: print the hash. The caller compares it, and a value that differs fails at once, with no retry.
# - the command fails with a connection error (the child's API is not reachable yet, for example just after its restart):
#   print the attempt and try again, for READ_RETRY_SECONDS (60) of real elapsed time at most, attempts included, then die "could not read <label>".
# - the command fails for another reason (a pod in error, a missing file): die at once, it will not get better by waiting.
read_hash() {
  local label=$1; shift
  local limit=${READ_RETRY_SECONDS:-60} pause=${READ_RETRY_SLEEP:-2} start=$SECONDS waited attempt=1 rc
  while :; do
    C "$@" > "$work/read.out" 2> "$work/read.err"; rc=$?
    if [ "$rc" -eq 0 ]; then sha < "$work/read.out"; return 0; fi
    if grep -qiE 'unable to connect to the server|i/o timeout|connection refused|connection reset|no route to host|TLS handshake timeout|dial tcp' "$work/read.err"; then
      waited=$((SECONDS - start))
      echo "read $label: attempt $attempt could not connect ($(head -c 200 "$work/read.err" | tr '\n' ' ')), waited ${waited}s of ${limit}s" >&2
      # real elapsed time: an attempt can itself take until the connection timeout, so no new attempt starts past the limit
      if [ $((waited + pause)) -ge "$limit" ]; then die "could not read $label: the child's API stayed unreachable for ${limit}s"; fi
      sleep "$pause"; attempt=$((attempt + 1))
    else
      die "could not read $label: $(head -c 300 "$work/read.err" | tr '\n' ' ')"
    fi
  done
}
