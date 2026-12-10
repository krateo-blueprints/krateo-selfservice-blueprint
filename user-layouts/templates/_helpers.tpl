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
  own variable.
*/ -}}
{{- define "user-layouts.trigger" -}}
matchConstraints:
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
  - name: hex
    expression: hash.sha256(variables.user).substring(0, 16)
  - name: name
    expression: '"dashboard-" + variables.hex'
{{- end -}}
