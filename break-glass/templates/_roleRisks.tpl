{{- /*
break-glass.roleRisks: which rights of a role lead to the Secrets of the platform, directly or indirectly. Argument: a list of RBAC rules.
Result: a JSON list of strings, empty when the role holds none. It is the SAME table as files/reads-secrets.jq (the controller's check
at run time, which can run jq where a template cannot): tests/roles-table.json holds the roles and the answer both must give, the jq side
is run by tests/predicate.sh and this side by tests/predicate_table_test.yaml (generated from the table by hack/gen-predicate-tests.py).
Read files/reads-secrets.jq for the reasoning; change the two together.
*/ -}}
{{- define "bg.inn" -}}{{- if has .x .a -}}1{{- end -}}{{- end -}}
{{- define "bg.has" -}}
{{- $f := "" -}}
{{- if has "*" .v -}}{{- $f = "1" -}}{{- end -}}
{{- range .want }}{{- if has . $.v }}{{- $f = "1" }}{{- end }}{{- end -}}
{{- $f -}}
{{- end -}}
{{- define "bg.res" -}}
{{- $f := "" -}}
{{- $want := .want -}}
{{- range .r }}
{{- $x := . }}
{{- if or (eq $x "*") (has $x $want) }}{{- $f = "1" }}{{- end }}
{{- if hasPrefix "*/" $x }}{{- range $want }}{{- if hasSuffix (trimPrefix "*" $x) . }}{{- $f = "1" }}{{- end }}{{- end }}{{- end }}
{{- end -}}
{{- $f -}}
{{- end -}}
{{- define "bg.grp" -}}{{- include "bg.has" (dict "v" .g "want" .want) -}}{{- end -}}
{{- define "break-glass.roleRisks" -}}
{{- $out := list -}}
{{- $write := list "create" "update" "patch" "delete" "deletecollection" "*" -}}
{{- range . -}}
{{- $v := .verbs | default list -}}
{{- $g := .apiGroups | default list -}}
{{- $r := .resources | default list -}}
{{- $lim := "" -}}
{{- if .resourceNames }}{{- $lim = printf " (only %s)" (slice .resourceNames 0 (min 4 (len .resourceNames)) | join ",") -}}{{- end -}}
{{- $core := include "bg.grp" (dict "g" $g "want" (list "")) -}}
{{- $readsSecret := include "bg.res" (dict "r" $r "want" (list "secrets")) -}}
{{- if and $core $readsSecret (include "bg.has" (dict "v" $v "want" (list "get" "list" "watch"))) }}{{- $out = append $out (printf "reads Secrets%s" $lim) }}{{- end -}}
{{- if and $core $readsSecret (include "bg.has" (dict "v" $v "want" $write)) }}{{- $out = append $out (printf "writes Secrets%s" $lim) }}{{- end -}}
{{- if include "bg.has" (dict "v" $v "want" (list "impersonate")) }}{{- $out = append $out (printf "impersonates %s%s" ($r | join ",") $lim) }}{{- end -}}
{{- if and $core (include "bg.res" (dict "r" $r "want" (list "serviceaccounts/token"))) (include "bg.has" (dict "v" $v "want" (list "create"))) }}{{- $out = append $out (printf "mints service account tokens%s" $lim) }}{{- end -}}
{{- $rbac := include "bg.grp" (dict "g" $g "want" (list "rbac.authorization.k8s.io")) -}}
{{- if and $rbac (include "bg.has" (dict "v" $v "want" (list "bind" "escalate"))) }}{{- $out = append $out (printf "binds or escalates roles%s" $lim) }}{{- end -}}
{{- if and $rbac (include "bg.has" (dict "v" $v "want" $write)) }}{{- $out = append $out (printf "writes RBAC objects%s" $lim) }}{{- end -}}
{{- $podWrite := and (include "bg.res" (dict "r" $r "want" (list "pods" "pods/exec" "pods/attach" "pods/portforward" "pods/proxy" "services/proxy" "nodes/proxy" "pods/ephemeralcontainers"))) (include "bg.has" (dict "v" $v "want" (list "create" "update" "patch"))) -}}
{{- $execGet := and (include "bg.res" (dict "r" $r "want" (list "pods/exec" "pods/attach" "pods/portforward" "pods/proxy" "services/proxy" "nodes/proxy"))) (include "bg.has" (dict "v" $v "want" (list "get"))) -}}
{{- if and $core (or $podWrite $execGet) }}{{- $out = append $out (printf "runs code in or proxies to pods (create/update/patch pods, exec, attach, portforward, proxy)%s" $lim) }}{{- end -}}
{{- if and (include "bg.grp" (dict "g" $g "want" (list "" "apps" "batch"))) (include "bg.res" (dict "r" $r "want" (list "deployments" "statefulsets" "daemonsets" "jobs" "cronjobs" "replicasets" "replicationcontrollers"))) (include "bg.has" (dict "v" $v "want" $write)) }}{{- $out = append $out (printf "writes workloads%s" $lim) }}{{- end -}}
{{- if and (include "bg.grp" (dict "g" $g "want" (list "admissionregistration.k8s.io" "policies.kyverno.io" "kyverno.io" "apiextensions.k8s.io"))) (include "bg.has" (dict "v" $v "want" $write)) }}{{- $out = append $out (printf "writes policies or definitions%s" $lim) }}{{- end -}}
{{- if and (include "bg.grp" (dict "g" $g "want" (list "certificates.k8s.io"))) (include "bg.has" (dict "v" $v "want" $write)) }}{{- $out = append $out (printf "writes certificate requests%s" $lim) }}{{- end -}}
{{- $comp := "" -}}{{- range $g }}{{- if or (eq . "*") (hasSuffix "composition.krateo.io" .) (eq . "core.krateo.io") }}{{- $comp = "1" }}{{- end }}{{- end -}}
{{- if and $comp (include "bg.has" (dict "v" $v "want" $write)) }}{{- $out = append $out (printf "writes compositions (the platform controllers' rights)%s" $lim) }}{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}
