{{- /*
  The values these templates cannot work without, enforced here and not by a nested `required` in
  values.schema.json (an installer copies that schema into its own CRD, where a nested `required`
  the CR does not satisfy fails the whole umbrella render). Renders nothing.
*/ -}}
{{- define "user-layouts.validate" -}}
{{- range $k := list "enabled" "namespace" "kyvernoRbac" }}
{{- if not (hasKey $.Values $k) }}
{{- fail (printf "%s is required (the chart's values.yaml sets it; an override must not remove it)" $k) }}
{{- end }}
{{- end }}
{{- if not .Values.enabled }}
{{- fail "enabled is false, so user-layouts would install nothing and report success. To turn per-person dashboard layouts off, do not install the chart: disable the feature that installs it, instead of setting enabled to false" }}
{{- end }}
{{- if not .Values.namespace }}
{{- fail "namespace is required: the namespace that holds every person's layout ConfigMap" }}
{{- end }}
{{- if not (hasKey .Values "gc") }}
{{- fail "gc is required (the chart's values.yaml sets it; an override must not remove it)" }}
{{- end }}
{{- range $k := list "reportsControllerSecretRead" "backgroundControllerSecretRead" "backgroundControllerRbacRead" "backgroundControllerServiceAccount" "cleanupControllerServiceAccount" }}
{{- if not (hasKey $.Values.kyvernoRbac $k) }}
{{- fail (printf "kyvernoRbac.%s is required" $k) }}
{{- end }}
{{- end }}
{{- end -}}

{{- /*
  The part both GeneratingPolicies share: what triggers them and the three variables every object name and
  subject is built from. Rendered at the policy spec's indentation 0; the caller indents it and appends its
  own variable. (dict "ctx" . "person" <true = a Person object, false = the session Secret>)
*/ -}}
{{- define "user-layouts.trigger" -}}
matchConstraints:
{{- if .person }}
{{ include "sign-in-trigger.personConstraints" .ctx | indent 2 }}
matchConditions:
  # Blocked, Reserved, a machine or a missing status: not evaluated, so whatever exists stays as it is.
  - name: is-active
    expression: object.?status.state.orValue("") == "Active"
  - name: is-human
    expression: object.?status.principal.orValue("") == "human"
variables:
  - name: user
    expression: object.spec.username
{{- else }}
  resourceRules:
    - apiGroups: [""]
      apiVersions: [v1]
      operations: [CREATE, UPDATE]
      resources: [secrets]
  namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: krateo-system
  objectSelector:
    matchLabels:
      authn.krateo.io/principal: human
matchConditions:
  # Implies the name ends in -clientconfig, so step-up Secrets (-clientconfig-stepup) and any
  # other Secret never match.
  - name: is-canonical
    expression: >-
      object.metadata.?annotations[?"authn.krateo.io/username"].orValue("") != "" &&
      object.metadata.name == object.metadata.annotations["authn.krateo.io/username"] + "-clientconfig"
  # A trigger name over 63 characters fails every write (it becomes a label value), so skip it cleanly.
  - name: trigger-name-fits-a-label
    expression: size(object.metadata.name) <= 63
variables:
  - name: user
    expression: object.metadata.annotations["authn.krateo.io/username"]
{{- end }}
  - name: hex
    expression: hash.sha256(variables.user).substring(0, 16)
  - name: name
    expression: '"dashboard-" + variables.hex'
{{- end -}}

{{- /*
The one place that says "this person gets nothing new" (same two sources as tenant-onboarding, kept in step with it).
It is used twice, from the same text, so the two can never drift apart: by the GeneratingPolicies (the Secret is `object`)
and by the DeletingPolicy (the Secret is the one named by the trigger label, `variables.secret`). The caller passes the
expression that yields the person's session Secret: (dict "ctx" . "secret" "object"). A GeneratingPolicy started by a Person object passes
(dict "ctx" . "person" true) instead: the username, the groups and the label are then read from that object.
  - ledger: an entry for the person in <noAccess.ledger.namespace>/<noAccess.ledger.configMap> (the trial ledger); key = the
    Secret's name without "-clientconfig" (the expression tenant-trial-relogin uses); administrators exempt, by the groups
    annotation with or without the slash. A missing ledger, a ledger without data, an entry
    with an EMPTY value and a person without an entry all allow. A non-empty value of any kind (also one that is not a time) is an entry.
  - mark: label identity.krateo.io/access=none on the person's namespace tenant-<username label> (a person without that
    label or without the namespace is not marked). Any other value or no label is access.
A source that cannot be READ is an error, never "no access" and never "access": `noAccess` joins the two sources in a list
literal, which is strict (one erroring element makes the whole list an error), and not with `||`, which would let one source
that says yes hide the other's failed read. A generating policy that errors generates and changes nothing; the deleting policy
that errors deletes nothing; the next sign-in or sweep retries.
A third source later (authn's Person object) is one more variable and one more element of that list, here only.
With no access the access policy and the layout policy generate nothing, and the DeletingPolicy removes the person's Role and
RoleBinding (never the layout ConfigMap, so the person's saved layout stays).
*/ -}}
{{- define "user-layouts.noAccessVariables" -}}
{{- $s := .secret | default "object" -}}
{{- $person := .person | default false -}}
{{- with .ctx -}}
- name: ledger
  expression: {{ printf "dyn(resource.Get(\"v1\", \"configmaps\", %s, %s))" (.Values.noAccess.ledger.namespace | toJson) (.Values.noAccess.ledger.configMap | toJson) | quote }}
- name: ledgered
  expression: >-
    dyn(variables.ledger).?data[?{{ if $person }}variables.user{{ else }}{{ $s }}.metadata.name.substring(0, size({{ $s }}.metadata.name) - size("-clientconfig")){{ end }}].orValue("") != ""
- name: ledgerExempt
  expression: >-
    {{ if $person }}object.?status.issuedGroups.orValue([]){{ else }}{{ $s }}.metadata.?annotations[?"authn.krateo.io/groups"].orValue("").split("\n"){{ end }}
    .exists(g, (g.startsWith("/") ? g.substring(1) : g) in {{ $ag := list }}{{ range .Values.noAccess.ledger.adminGroups }}{{ $ag = append $ag (trimPrefix "/" .) }}{{ end }}{{ $ag | toJson }})
- name: personNamespace
  expression: dyn(resource.Get("v1", "namespaces", "", "tenant-" + {{ $s }}.metadata.?labels[?"authn.krateo.io/username-label"].orValue(variables.user)))
- name: marked
  expression: >-
    variables.personNamespace != null &&
    dyn(variables.personNamespace).?metadata.labels[?"identity.krateo.io/access"].orValue("") == "none"
- name: noAccess
  expression: '[variables.ledgered && !variables.ledgerExempt, variables.marked].exists(x, x)'
{{- end -}}
{{- end -}}

{{- /*
Trigger person only: why this person gets no layout objects now, or "". The Person object stays when a person leaves, and the DeletingPolicy
removes the layout once the session Secret is gone. So a layout that does not exist is created only while the sign-in is known to be open;
without that the two would undo each other at every scan. An existing layout is kept up to date.
*/ -}}
{{- define "user-layouts.reason" -}}
- name: existing
  expression: dyn(resource.Get("v1", "configmaps", {{ .Values.namespace | toJson }}, variables.name))
- name: reason
  expression: >-
    variables.noAccess ? "no-access" :
    variables.existing != null ? "" :
{{ include "sign-in-trigger.noOpenSignIn" . | indent 4 }}
{{- end -}}
