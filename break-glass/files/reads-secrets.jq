# Which rights of a role lead to the Secrets of the platform, directly or indirectly.
# Input: a Role or ClusterRole (an object with .rules) or a bare list of rules. Output: a list of strings, one per right found; empty means
# the role holds none. The Helm template break-glass.roleRisks (templates/_helpers.tpl) implements the SAME table; tests/roles-table.json
# holds the roles and the answer both must give, and CI runs the table against the two.
# The content follows the platform's privileged-rights review (reads Secrets, impersonate, token minting, bind/escalate, RBAC writes, pods
# and exec/attach/portforward/proxy, workloads, policies and definitions, certificates, compositions). A rule limited by resourceNames STILL
# counts: a role that reads one named Secret can read exactly the wrong one. `get` on exec/attach/portforward/proxy counts (the WebSocket
# way needs only get). A resource of "*" or a subresource wildcard such as "*/exec" counts.
def inn($a; $x): $a | any(.[]; . == $x);
def has($v; $want): inn($v; "*") or ($want | any(.[]; . as $w | inn($v; $w)));
def res($r; $want): $r | any(.[]; . as $x | $x == "*" or inn($want; $x) or ($x | startswith("*/") and ($want | any(.[]; endswith($x[1:])))));
def grp($g; $want): inn($g; "*") or ($want | any(.[]; . as $w | inn($g; $w)));
def write: ["create","update","patch","delete","deletecollection","*"];
def risks:
  (.verbs // []) as $v | (.apiGroups // []) as $g | (.resources // []) as $r
  | [
      (if grp($g; [""]) and res($r; ["secrets"]) and has($v; ["get","list","watch"]) then "reads Secrets" else empty end),
      (if grp($g; [""]) and res($r; ["secrets"]) and has($v; write) then "writes Secrets" else empty end),
      (if has($v; ["impersonate"]) then "impersonates" else empty end),
      (if grp($g; [""]) and res($r; ["serviceaccounts/token"]) and has($v; ["create"]) then "mints service account tokens" else empty end),
      (if grp($g; ["rbac.authorization.k8s.io"]) and has($v; ["bind","escalate"]) then "binds or escalates roles" else empty end),
      (if grp($g; ["rbac.authorization.k8s.io"]) and has($v; write) then "writes RBAC objects" else empty end),
      (if grp($g; [""]) and ((res($r; ["pods","pods/exec","pods/attach","pods/portforward","pods/proxy","services/proxy","nodes/proxy","pods/ephemeralcontainers"]) and has($v; ["create","update","patch"]))
          or (res($r; ["pods/exec","pods/attach","pods/portforward","pods/proxy","services/proxy","nodes/proxy"]) and has($v; ["get"])))
        then "runs code in or proxies to pods (create/update/patch pods, exec, attach, portforward, proxy)" else empty end),
      (if grp($g; ["","apps","batch"]) and res($r; ["deployments","statefulsets","daemonsets","jobs","cronjobs","replicasets","replicationcontrollers"]) and has($v; write) then "writes workloads" else empty end),
      (if grp($g; ["admissionregistration.k8s.io","policies.kyverno.io","kyverno.io","apiextensions.k8s.io"]) and has($v; write) then "writes policies or definitions" else empty end),
      (if grp($g; ["certificates.k8s.io"]) and has($v; write) then "writes certificate requests" else empty end),
      (if ($g | any(.[]; . == "*" or endswith("composition.krateo.io") or . == "core.krateo.io")) and has($v; write) then "writes compositions (the platform controllers' rights)" else empty end)
    ];
(if type == "array" then . else (.rules // []) end) | [.[] | risks[]]
