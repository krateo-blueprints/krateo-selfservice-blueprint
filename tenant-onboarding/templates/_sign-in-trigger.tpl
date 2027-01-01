{{- /*
What starts the policies of this chart: the session Secret of a sign-in (trigger: secret, the default) or authn's Person object
(trigger: person). THE SAME FILE stands in tenant-onboarding and user-layouts
(hack/check-sign-in-trigger-copies.sh compares them). See docs/sign-in-trigger.md.
*/ -}}

{{- /*
Refuses a setting that would leave people out without a word. The first part looks at the values only. The second looks at the cluster, so it
bites on a real install and never under `helm template` (there kube-system is not found, and nothing can be checked).
*/ -}}
{{- define "sign-in-trigger.check" -}}
{{- range $k := list "trigger" "person" }}
{{- if not (hasKey $.Values $k) }}{{ fail (printf "%s is required (the chart's values.yaml sets it; an override must not remove it)" $k) }}{{ end }}
{{- end }}
{{- if not (has .Values.trigger (list "secret" "person")) }}{{ fail "trigger must be \"secret\" or \"person\"" }}{{ end }}
{{- if eq .Values.trigger "person" }}
{{- $p := .Values.person }}
{{- range $k := list "namespace" "authnNamespace" "authnConfigMap" }}
{{- if not (index $p $k) }}{{ fail (printf "person.%s is required by trigger person. Nothing was changed." $k) }}{{ end }}
{{- end }}
{{- if lookup "v1" "Namespace" "" "kube-system" }}
{{- $crd := lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "people.person.authn.krateo.io" }}
{{- if not $crd }}{{ fail "the Person trigger needs authn's Person definition (chart authn-crds), which this cluster does not have. Nothing was changed." }}{{ end }}
{{- $status := dict }}
{{- range $v := $crd.spec.versions }}
{{- if and (eq $v.name "v1alpha1") $v.served }}{{ $status = dig "schema" "openAPIV3Schema" "properties" "status" "properties" dict $v }}{{ end }}
{{- end }}
{{- range $k := list "issuedGroups" "credentialUntil" "account" "signInEnded" }}
{{- if not (hasKey $status $k) }}{{ fail (printf "the Person trigger needs the field status.%s, which authn's Person definition on this cluster does not have: update the chart authn-crds first. Nothing was changed." $k) }}{{ end }}
{{- end }}
{{- $cm := lookup "v1" "ConfigMap" $p.authnNamespace $p.authnConfigMap }}
{{- if not $cm }}{{ fail "the Person trigger needs authn's settings: the ConfigMap that person.authnNamespace and person.authnConfigMap name is not there. If authn is installed under another name or elsewhere, set these two values to its settings ConfigMap; if it is not installed, install it first. Nothing was changed." }}{{ end }}
{{- $data := $cm.data | default dict }}
{{- if ne (toString (get $data "AUTHN_PEOPLE_NAMESPACE")) $p.namespace }}{{ fail "the Person trigger needs authn's people.namespace to be the value of person.namespace. Nothing was changed." }}{{ end }}
{{- if ne (toString (get $data "AUTHN_PEOPLE_INCLUDE_GROUPS")) "true" }}{{ fail "the Person trigger needs authn's people.includeGroups: true. Nothing was changed." }}{{ end }}
{{- if ne (toString (get $data "AUTHN_PEOPLE_INCLUDE_ACCOUNT")) "true" }}{{ fail "the Person trigger needs authn's people.includeAccount: true. Nothing was changed." }}{{ end }}
{{- end }}
{{- end }}
{{- end -}}

{{- /* Which objects start a policy with trigger person. Who of them counts is in the policy's own conditions. */ -}}
{{- define "sign-in-trigger.personConstraints" -}}
resourceRules:
  - apiGroups: [person.authn.krateo.io]
    apiVersions: [v1alpha1]
    operations: [CREATE, UPDATE]
    resources: [people]
namespaceSelector:
  matchLabels:
    kubernetes.io/metadata.name: {{ .Values.person.namespace }}
{{- end -}}

{{- /*
Why this person may not get something NEW now, as one CEL expression; "" = they may. Only a sign-in that is known to be still open counts:
a value that is missing is unknown, and unknown creates nothing.
*/ -}}
{{- define "sign-in-trigger.noOpenSignIn" -}}
object.?status.credentialUntil.orValue("") == "" ? "credential-unknown" :
timestamp(object.status.credentialUntil) <= time.now() ? "credential-expired" :
!object.?status.signInEnded.hasValue() ? "sign-in-unknown" :
object.status.signInEnded != false ? "sign-in-ended" : ""
{{- end -}}

{{- /*
Kyverno's rights for Person objects: the trigger, read-only. (dict "ctx" . "prefix" <name prefix>). The reports controller asks for the same:
Kyverno 1.19.2 calls a policy ready only if that controller can read its trigger kind (kyverno/kyverno#18351).
*/ -}}
{{- define "sign-in-trigger.rbac" -}}
{{- $prefix := .prefix }}
{{- with .ctx }}
{{- if eq .Values.trigger "person" }}
{{- range $c := list "background" "reports" }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: {{ $prefix }}:kyverno-{{ $c }}-people
  labels:
    rbac.kyverno.io/aggregate-to-{{ $c }}-controller: "true"
rules:
  - apiGroups: [person.authn.krateo.io]
    resources: [people]
    verbs: [get, list, watch]
{{- end }}
{{- end }}
{{- end }}
{{- end -}}
