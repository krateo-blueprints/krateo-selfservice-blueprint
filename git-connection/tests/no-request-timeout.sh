#!/bin/sh
# Refuses kubectl's --request-timeout in the scripts of a folder (default: files): with it, kubectl no longer takes the pod's own
# login and asks localhost:8080. Limit a call from outside, with timeout(1). Comment lines may name the option.
dir=${1:-files}
[ -d "$dir" ] || { echo "no such folder: $dir"; exit 2; }
if grep -rnE --include='*.sh' '^[^#]*--request-timeout' "$dir"; then
  echo "use: timeout <seconds> kubectl ..."
  exit 1
fi
