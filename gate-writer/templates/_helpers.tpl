{{- define "gate-writer.image" -}}
{{- $i := .Values.image -}}
{{- $tag := default .Chart.Version $i.tag -}}
{{- if $i.digest -}}{{ printf "%s:%s@%s" $i.repository $tag $i.digest }}{{- else -}}{{ printf "%s:%s" $i.repository $tag }}{{- end -}}
{{- end -}}

{{- define "gate-writer.labels" -}}
app.kubernetes.io/name: gate-writer
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: krateo-blueprint-rollout
{{- end -}}

{{- /* slot name, 1-based: krateo-bp-gate-slot-01. The program derives the same names (internal/gatewriter/build.go SlotName). */ -}}
{{- define "gate-writer.slot" -}}
{{- printf "krateo-bp-gate-slot-%02d" (int .) -}}
{{- end -}}

{{- /* the levels map as the program reads it: {"<acr key>": {"acr": ..., "group": ...}} */ -}}
{{- define "gate-writer.levels" -}}
{{- $out := dict -}}
{{- range $k, $v := .Values.levels -}}
{{- $_ := set $out $k (dict "acr" $v.acr "group" $v.group) -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /* the level a person needs to write gate-writer-releases: levels[releaseLevel], or the only entry of levels. */ -}}
{{- define "gate-writer.releaseLevel" -}}
{{- $k := .Values.releaseLevel -}}
{{- if and (not $k) (eq (len .Values.levels) 1) -}}{{- $k = first (keys .Values.levels) -}}{{- end -}}
{{- if not $k -}}{{- fail "gate-writer: levels has more than one entry: name in releaseLevel the one a person needs to write a release" -}}{{- end -}}
{{- if not (hasKey .Values.levels $k) -}}{{- fail "gate-writer: releaseLevel must be one of the keys of levels" -}}{{- end -}}
{{- get .Values.levels $k | toJson -}}
{{- end -}}

{{- /* A duration written as the program reads it (h, m, s parts: 30s, 5m, 1m30s) in whole seconds. Anything else fails the render. */ -}}
{{- define "gate-writer.seconds" -}}
{{- $d := . | toString -}}
{{- if not (regexMatch "^([0-9]+h)?([0-9]+m)?([0-9]+s)?$" $d) -}}{{- fail "gate-writer: a duration (interval, clientTimeout, roundDeadline) must be written with h, m and s parts, such as 30s, 5m or 1m30s" -}}{{- end -}}
{{- if eq $d "" -}}{{- fail "gate-writer: a duration is empty" -}}{{- end -}}
{{- $t := 0 -}}
{{- range $m := regexFindAll "[0-9]+[hms]" $d -1 -}}
{{-   $n := int (regexFind "[0-9]+" $m) -}}
{{-   $u := regexFind "[hms]$" $m -}}
{{-   $t = add $t (mul $n (ternary 3600 (ternary 60 1 (eq $u "m")) (eq $u "h"))) -}}
{{- end -}}
{{- $t -}}
{{- end -}}

{{- /*
The spec of the policy krateo-console-reports-writers, as JSON (templates/reports-writers.yaml renders it, the gate check compares the live one with it).
A composition controller runs as <plural>-v<version with dashes>, so an entry names the namespace and the plural and holds for every version: during an update
the old and the new controller both write. `unchanged` lets a write pass that touches neither the data nor the labels (owner references, finalizers).
*/ -}}
{{- define "gate-writer.reportsPolicy" -}}
{{- $w := list -}}
{{- range .Values.consoleReports.writers -}}
{{- $w = append $w (dict "account" (list (printf "^system:serviceaccount:%s:%s-v[0-9]+(-[0-9]+)*$" .namespace .plural)) "blueprint" (list .blueprint) "consoles" .consoles) -}}
{{- end -}}
{{- $names := "%s.?data.blueprint.orValue('') + '/' + %s.?data.console.orValue('')" -}}
{{- $free := "variables.unchanged || variables.rootCA || " -}}
{{- $where := printf "ConfigMap in %s" .Values.consoleReports.namespace -}}
{{- dict
  "failurePolicy" "Fail"
  "matchConstraints" (dict
    "namespaceSelector" (dict "matchLabels" (dict "kubernetes.io/metadata.name" .Values.consoleReports.namespace))
    "resourceRules" (list (dict "apiGroups" (list "") "apiVersions" (list "v1") "operations" (list "CREATE" "UPDATE") "resources" (list "configmaps") "scope" "*")))
  "variables" (list
    (dict "name" "writers" "expression" ($w | toJson))
    (dict "name" "own" "expression" "variables.writers.filter(w, request.userInfo.username.matches(w.account[0]))")
    (dict "name" "names" "expression" (printf $names "object" "object"))
    (dict "name" "unchanged" "expression" "oldObject != null && object.?data.orValue({}) == oldObject.?data.orValue({}) && object.?binaryData.orValue({}) == oldObject.?binaryData.orValue({}) && object.metadata.?labels.orValue({}) == oldObject.metadata.?labels.orValue({})")
    (dict "name" "rootCA" "expression" "object.metadata.?name.orValue('') == 'kube-root-ca.crt' && request.userInfo.username in ['system:serviceaccount:kube-system:root-ca-cert-publisher', 'system:kube-controller-manager']"))
  "validations" (list
    (dict "reason" "Forbidden" "expression" (printf "%s!request.userInfo.username.matches('^system:serviceaccount:[^:]+:cdc-pool-')" $free)
      "message" (printf "%s: this controller is a pool that several blueprints share, so its account does not say whose console report this is. The blueprint that writes the report needs a controller of its own (gate-writer, consoleReports.writers)." $where))
    (dict "reason" "Forbidden" "expression" (printf "%svariables.own.size() > 0" $free)
      "message" (printf "%s: only the controllers listed in the gate-writer chart (consoleReports.writers) write console reports." $where))
    (dict "reason" "Forbidden" "expression" (printf "%sobject.metadata.?labels[?'krateo.io/purpose'].orValue('') == 'console-state'" $free)
      "message" (printf "%s: only console reports are kept here, and each carries the label krateo.io/purpose=console-state." $where))
    (dict "reason" "Forbidden" "expression" (printf "%svariables.own.size() == 0 || variables.own.exists(w, w.consoles.exists(c, variables.names == w.blueprint[0] + '/' + c))" $free)
      "message" (printf "%s: this controller may not report on this blueprint and console; consoleReports.writers of the gate-writer chart says which ones it may." $where))
    (dict "reason" "Forbidden" "expression" (printf "%soldObject == null || variables.names == %s" $free (printf $names "oldObject" "oldObject"))
      "message" (printf "%s: the blueprint and the console of a report never change; delete the report and write a new one." $where)))
  | toJson -}}
{{- end -}}
