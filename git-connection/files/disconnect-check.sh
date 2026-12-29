#!/bin/sh
# Removes a connection only when nothing that still needs its token is left. Looks on the parent (the customer's namespace) and inside
# every platform of the customer. Anything that cannot be read blocks: the connection stays and the reason says why.
# The check and the removal are one run, so an old answer can never remove anything.
set -u
: "${NS:?}" "${RELEASE:?}" "${COMPOSITION:?}" "${CUSTOMER_NS:?}" "${KINDS:?}"
TMP="${TMPDIR:-/tmp}"

# One call to one cluster. Arguments: kubeconfig file (empty for the main platform: the pod's own login), then kubectl's. The time
# limit is applied from outside: with kubectl's own option set it no longer takes the pod's login. A call that was stopped is a
# call that "could not be asked", so it blocks.
on() {
  cfg_=$1; shift
  if [ -n "$cfg_" ]; then timeout 30 kubectl --kubeconfig "$cfg_" "$@"; else timeout 30 kubectl "$@"; fi
}

# The first line of kubectl's error, for the pod's log only, never the status. Addresses and account names are taken out, and
# nothing is quoted from a kubeconfig that could not be loaded.
why() {
  line=$(head -n 1 "$TMP/err")
  [ -n "$line" ] || line="kubectl gave no error text (no answer in time, or it was stopped)"
  case $line in
    *"loading config"*|*yaml*|*unmarshal*) echo "a kubeconfig could not be loaded" >&2; return ;;
  esac
  printf '%s\n' "$line" | sed -E -e 's#[a-z]+://[^ "]+#<address>#g' -e 's#([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?#<address>#g' \
    -e 's#lookup [^ :]+#lookup <address>#g' -e 's#User "[^"]*"#User <account>#g' >&2
}

result() { # state reason
  kubectl create configmap "git-connection-disconnect-$RELEASE" -n "$NS" --from-literal=state="$1" --from-literal=reason="$2" \
    --from-literal=checkedAt="$(date -u +%Y-%m-%dT%H:%M:%SZ)" --dry-run=client -o yaml \
    | on "" apply -f - >/dev/null
}
# The reason may name the customer's objects: it goes into the result only, not into the pod's log.
block() { echo "blocked, see the result for the reason"; result blocked "$1" || { echo "the result could not be written"; exit 1; }; exit 0; }

# 0 the cluster serves the resource, 1 it does not, 2 it could not be asked. Arguments: resource.group, kubeconfig file.
# "Not served" counts as "nothing left", so no error ever means it, a 404 included: something between here and the cluster can
# answer 404 too. It takes the cluster's own list of groups, known by a group every API server has, without ours in it, or
# complete answers about our group that do not name the resource. Other groups that do not answer change nothing.
served() {
  group=${1#*.}; plural=${1%%.*}
  answer=$(on "$2" get --raw /apis 2>"$TMP/err") || { why; return 2; }
  printf '%s' "$answer" | jq -e '.kind == "APIGroupList" and ([.groups[].name] | any(. == "apps" or . == "apiregistration.k8s.io"))' >/dev/null 2>&1 || return 2
  present=$(printf '%s' "$answer" | jq -r --arg g "$group" '[.groups[] | select(.name == $g)] | length') || return 2
  [ "$present" != 0 ] || return 1
  versions=$(printf '%s' "$answer" | jq -r --arg g "$group" '.groups[] | select(.name == $g) | .versions[].version') || return 2
  [ -n "$versions" ] || return 2
  for v in $versions; do
    answer=$(on "$2" get --raw "/apis/$group/$v" 2>"$TMP/err") || { why; return 2; }
    found=$(printf '%s' "$answer" | jq -r --arg n "$plural" '[.resources[] | select(.name == $n)] | length') || return 2
    case $found in
      0) ;;
      [1-9]*) return 0 ;;
      *) return 2 ;;
    esac
  done
  return 1
}

# Prints the objects of a resource that would still use the token (no "keep" mark), as namespace/name in two lists: "left", and "going" for
# those already being deleted. Fails when that cannot be known: 3 for no right to list.
remaining() { # resource.group, kubeconfig file, then the scope options
  res=$1; cfg=$2; shift 2
  served "$res" "$cfg"
  case $? in
    1) echo '{"left":[],"going":[]}'; return 0 ;;
    2) return 1 ;;
  esac
  if ! out=$(on "$cfg" get "$res" "$@" -o json 2>"$TMP/err"); then
    why
    grep -q Forbidden "$TMP/err" && return 3
    return 1
  fi
  printf '%s' "$out" | jq -ce '[.items[] | select((.metadata.annotations["krateo.io/deletion-policy"] // "") != "orphan")
      | {name: "\(.metadata.namespace)/\(.metadata.name)", going: (.metadata.deletionTimestamp != null)}]
    | {left: [.[] | select(.going | not) | .name], going: [.[] | select(.going) | .name]}' 2>/dev/null
}

# The two lists as a text that says what to do; "none" when both are empty. At most five names of each, and a name is cut after 120
# characters: customers choose them. Arguments: the lists, the place, who can do it (may be empty).
still_there() {
  printf '%s' "$1" | jq -r --arg place "$2" --arg who "$3" '
    def names: "(\(length)): " + (.[:5] | map(if length > 120 then .[:120] + "..." else . end) | join(", ")) + (if length > 5 then " and \(length - 5) more" else "" end) + ".";
    if (.left + .going | length) == 0 then "none" else [
      (.left | select(length > 0) | "Repository objects \($place) still use this connection \(names) To keep a repository on GitHub, set the annotation krateo.io/deletion-policy: orphan on its object. To give it up, delete the object: the repository on GitHub is deleted too."),
      (.going | select(length > 0) | "Repository objects \($place) are being deleted, but the deletion has not finished \(names) The status of each says why. If GitHub no longer answers for one, set the annotation krateo.io/deletion-policy: orphan on it: the object then goes, and the repository stays on GitHub and has to be deleted there."),
      ($who | select(. != "")), "This is checked again by itself."] | join(" ") end' 2>/dev/null
}

for kind in $KINDS; do
  lists=$(remaining "$kind" "" -n "$CUSTOMER_NS")
  case $? in
    0) ;;
    3) block "The check has no right to list the repository objects on the main platform." ;;
    *) block "The repository objects on the main platform can't be read." ;;
  esac
  text=$(still_there "$lists" "on the main platform" "Only an administrator of the main platform can do this.")
  [ -n "$text" ] || block "The repository objects on the main platform can't be read."
  [ "$text" = none ] || block "$text"
done

platforms=""
served selfservicekrateoes.composition.krateo.io ""
case $? in
  0) list=$(on "" -n "$CUSTOMER_NS" get selfservicekrateoes.composition.krateo.io -o json 2>"$TMP/err") \
       || { why; block "The customer's platforms can't be listed."; }
     platforms=$(printf '%s' "$list" | jq -r '.items[] | .status.childAccess.secretRef.name // "-"') || block "The customer's platforms can't be listed." ;;
  2) block "The customer's platforms can't be listed." ;;
esac

i=0
for secret in $platforms; do
  i=$((i + 1))
  [ "$secret" != "-" ] || block "A platform of this customer publishes no read access, so it can't be read."
  data=$(on "" -n "$CUSTOMER_NS" get secret "$secret" -o jsonpath='{.data.kubeconfig}' 2>"$TMP/err") || { why; block "The read access of a platform can't be read."; }
  [ -n "$data" ] || block "The read access of a platform is empty."
  printf '%s' "$data" | base64 -d > "$TMP/platform-$i" || block "The read access of a platform can't be read."
  for kind in $KINDS; do
    lists=$(remaining "$kind" "$TMP/platform-$i" -A)
    case $? in
      0) ;;
      3) block "The check has no right to list the repositories inside the customer's platform. The platform's read access must be given that right." ;;
      *) block "A platform of this customer can't be read." ;;
    esac
    text=$(still_there "$lists" "inside the customer's platform" "")
    [ -n "$text" ] || block "A platform of this customer can't be read."
    [ "$text" = none ] || block "$text"
  done
done

result clear "Nothing still uses the connection. It is being removed." || { echo "the result could not be written"; exit 1; }
on "" -n "$NS" delete gitconnections.composition.krateo.io "$COMPOSITION" --wait=false \
  || block "Nothing uses the connection, but it could not be removed."
echo "removed"
