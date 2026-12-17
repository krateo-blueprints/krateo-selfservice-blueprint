{{- /* The username the apiserver records for Kyverno's background controller, and for its cleanup controller. */}}
{{- define "break-glass.bgUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.backgroundController.namespace .Values.backgroundController.name }}
{{- end }}
{{- define "break-glass.cleanupUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.cleanupController.namespace .Values.cleanupController.name }}
{{- end }}
{{- /* A duration of hours and minutes ("2h", "90m", "1h30m") as whole minutes. */}}
{{- define "break-glass.minutes" -}}
{{- $h := 0 -}}{{- $m := 0 -}}
{{- if regexMatch "^[1-9][0-9]*h" . -}}{{- $h = int (regexFind "^[0-9]+" .) -}}{{- end -}}
{{- if regexMatch "[1-9][0-9]*m$" . -}}{{- $m = int (regexFind "[0-9]+m$" . | trimSuffix "m") -}}{{- end -}}
{{ add (mul $h 60) $m }}
{{- end }}
{{- /* Render-time checks that no CRD or policy can make: the values must agree with each other. */}}
{{- define "break-glass.validate" -}}
{{- if not (has .Values.defaultRole .Values.allowedRoles) -}}{{- fail (printf "break-glass: defaultRole %q is not in allowedRoles" .Values.defaultRole) -}}{{- end -}}
{{- if gt (include "break-glass.minutes" .Values.defaultDuration | int) (include "break-glass.minutes" .Values.maxDuration | int) -}}{{- fail "break-glass: defaultDuration is longer than maxDuration" -}}{{- end -}}
{{- if le (include "break-glass.minutes" .Values.recordRetention | int) (include "break-glass.minutes" .Values.maxDuration | int) -}}{{- fail "break-glass: recordRetention must be longer than maxDuration" -}}{{- end -}}
{{- end }}
{{- /* Every group that may file or decide, once. */}}
{{- define "break-glass.fileGroups" -}}
{{ concat .Values.requesterGroups .Values.approverGroups | uniq | toJson }}
{{- end }}
{{- /* The CEL predicate "this ClusterRoleBinding is a break-glass one" for `obj` (object or oldObject). One definition feeds the
webhook match condition and the policy's variables, so the scope the API server sends to Kyverno and the scope the policy decides
on cannot drift apart. */}}
{{- define "break-glass.protected" -}}
{{ .obj }} != null && has({{ .obj }}.metadata) && ({{ .obj }}.metadata.name.startsWith({{ .root.Values.bindingPrefix | quote }})
        || {{ .obj }}.metadata.?labels[?"breakglass.krateo.io/grant"].hasValue())
{{- end }}
{{- /*
THE GENERATING POLICIES RE-STATE THE GUARD. Kyverno's generate webhook runs beside the validating webhooks, not after them: it sees a
request that krateo-break-glass-grant is about to refuse (the object after the decision stamp, the old object, the user), and it would
generate from it. A refused approval must generate nothing, so each generating policy carries, as match conditions, the conditions
under which the guard ADMITS the step it generates for. These snippets are self-contained CEL over `request`, `object` and
`oldObject` (match conditions cannot read variables), written once here and used by both generating policies.
*/}}
{{- define "break-glass.cel.isApprover" -}}
(!request.userInfo.username.startsWith("system:serviceaccount:") && (has(request.userInfo.groups) ? request.userInfo.groups : []).exists(g, g in {{ .Values.approverGroups | toJson }}))
{{- end }}
{{- define "break-glass.cel.isRequester" -}}
(!request.userInfo.username.startsWith("system:serviceaccount:") && (has(request.userInfo.groups) ? request.userInfo.groups : []).exists(g, g in {{ include "break-glass.fileGroups" . }}))
{{- end }}
{{- /* An approval the guard admits: a Pending grant, decided Approved, by an approver who is neither its requester nor its subject, stamped with that approver. */}}
{{- define "break-glass.cel.approvalValid" -}}
(request.operation == "UPDATE"
        && has(oldObject.status) && has(oldObject.status.phase) && oldObject.status.phase == "Pending"
        && (has(oldObject.spec.decision) ? oldObject.spec.decision : "Pending") == "Pending"
        && object.spec.decision == "Approved"
        && {{ include "break-glass.cel.isApprover" . }}
        && has(object.status) && has(object.status.phase) && object.status.phase == "Active"
        && has(object.status.approvedBy) && string(object.status.approvedBy) == request.userInfo.username
        && object.metadata.?annotations[?"breakglass.krateo.io/decided-by"].orValue("") == request.userInfo.username
        && request.userInfo.username != oldObject.metadata.?annotations[?"breakglass.krateo.io/requested-by"].orValue("")
        && request.userInfo.username != string(object.spec.subject))
{{- end }}
{{- /* A rejection the guard admits: a Pending grant, decided Rejected, by an approver. */}}
{{- define "break-glass.cel.rejectionValid" -}}
(request.operation == "UPDATE"
        && has(oldObject.status) && has(oldObject.status.phase) && oldObject.status.phase == "Pending"
        && (has(oldObject.spec.decision) ? oldObject.spec.decision : "Pending") == "Pending"
        && object.spec.decision == "Rejected"
        && {{ include "break-glass.cel.isApprover" . }}
        && has(object.status) && has(object.status.phase) && object.status.phase == "Rejected"
        && object.metadata.?annotations[?"breakglass.krateo.io/decided-by"].orValue("") == request.userInfo.username)
{{- end }}
{{- /* A filing the guard admits: a requester files a Pending grant with the platform's stamps. */}}
{{- define "break-glass.cel.filingValid" -}}
(request.operation == "CREATE"
        && {{ include "break-glass.cel.isRequester" . }}
        && (has(object.spec.decision) ? object.spec.decision : "Pending") == "Pending"
        && has(object.status) && has(object.status.phase) && object.status.phase == "Pending" && size(object.status) == 1
        && object.metadata.?annotations[?"breakglass.krateo.io/requested-by"].orValue("") == request.userInfo.username)
{{- end }}
{{- /* The expiry the guard admits: Kyverno's background controller moves an Active grant to Expired. */}}
{{- define "break-glass.cel.expiryValid" -}}
(request.operation == "UPDATE"
        && request.userInfo.username == {{ include "break-glass.bgUser" . | quote }}
        && has(oldObject.status) && has(oldObject.status.phase) && oldObject.status.phase == "Active"
        && has(object.status) && has(object.status.phase) && object.status.phase == "Expired")
{{- end }}
