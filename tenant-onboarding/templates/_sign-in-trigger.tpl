{{- /*
What starts the policies of this chart: the session Secret of a sign-in (trigger: secret, the default) or authn's Person object
(trigger: person). THE SAME FILE stands in tenant-onboarding and user-layouts, and so does files/relabel.py
(hack/check-sign-in-trigger-copies.sh compares them). See docs/sign-in-trigger.md.
*/ -}}

{{- /* "true" when anything of this release reads Person objects: the trigger, the comparison, or the relabel job towards Person. */ -}}
{{- define "sign-in-trigger.usesPerson" -}}
{{- if or (eq .Values.trigger "person") .Values.compare.enabled (and (ne .Values.relabel.mode "off") (eq .Values.relabel.target "person")) -}}true{{- end -}}
{{- end -}}

{{- /* The policies to render: the one that writes, then, while the comparison is on, one per trigger that only records what it would do. */ -}}
{{- define "sign-in-trigger.runs" -}}
{{- $runs := list (dict "source" .Values.trigger "compare" false "suffix" "") -}}
{{- if .Values.compare.enabled -}}
{{- $runs = append $runs (dict "source" "secret" "compare" true "suffix" "-compare-secret") -}}
{{- $runs = append $runs (dict "source" "person" "compare" true "suffix" "-compare-person") -}}
{{- end -}}
{{- $runs | toJson -}}
{{- end -}}

{{- /*
Refuses a setting that would leave people out without a word. The first part looks at the values only. The second looks at the cluster, so it
bites on a real install and never under `helm template` (there kube-system is not found, and nothing can be checked).
*/ -}}
{{- define "sign-in-trigger.check" -}}
{{- range $k := list "trigger" "person" "compare" "relabel" }}
{{- if not (hasKey $.Values $k) }}{{ fail (printf "%s is required (the chart's values.yaml sets it; an override must not remove it)" $k) }}{{ end }}
{{- end }}
{{- if not (has .Values.trigger (list "secret" "person")) }}{{ fail "trigger must be \"secret\" or \"person\"" }}{{ end }}
{{- if not (has (toString .Values.relabel.mode) (list "off" "report" "apply")) }}{{ fail "relabel.mode must be \"off\", \"report\" or \"apply\" (with the quotes: a bare off is read as false)" }}{{ end }}
{{- if not (has .Values.relabel.target (list "secret" "person")) }}{{ fail "relabel.target must be \"secret\" or \"person\"" }}{{ end }}
{{- if and (eq .Values.relabel.mode "apply") (ne .Values.relabel.target .Values.trigger) }}
{{- fail (printf "relabel.mode is apply towards %s while trigger is %s: the policy would stop updating every object the job changes. Set trigger first, or use report. Nothing was changed." .Values.relabel.target .Values.trigger) }}
{{- end }}
{{- if include "sign-in-trigger.usesPerson" . }}
{{- $p := .Values.person }}
{{- range $k := list "namespace" "authnNamespace" "authnConfigMap" }}
{{- if not (index $p $k) }}{{ fail (printf "person.%s is required by trigger person, compare.enabled and a relabel towards person. Nothing was changed." $k) }}{{ end }}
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
{{- if not $cm }}{{ fail (printf "the Person trigger needs authn's settings: there is no ConfigMap %s/%s (person.authnNamespace, person.authnConfigMap). If authn is installed under another name or elsewhere, set these two values to its settings ConfigMap; if it is not installed, install it first. Nothing was changed." $p.authnNamespace $p.authnConfigMap) }}{{ end }}
{{- $data := $cm.data | default dict }}
{{- if ne (toString (get $data "AUTHN_PEOPLE_NAMESPACE")) $p.namespace }}{{ fail (printf "the Person trigger needs authn's people.namespace: %s, the value of person.namespace. Nothing was changed." $p.namespace) }}{{ end }}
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
Conditions (a list of name and expression) as the start of ONE expression on one line: the name of the first that does not hold, else
what the caller writes after it.
*/ -}}
{{- define "sign-in-trigger.firstUnmet" -}}
{{- range . -}}
!({{ .expression | replace "\n" " " }}) ? {{ .name | toJson }} :{{ " " }}
{{- end -}}
{{- end -}}

{{- /*
Kyverno's rights for Person objects: the trigger, read-only. (dict "ctx" . "prefix" <name prefix>). The reports controller asks for the same:
Kyverno 1.19.2 calls a policy ready only if that controller can read its trigger kind (kyverno/kyverno#18351).
*/ -}}
{{- define "sign-in-trigger.rbac" -}}
{{- $prefix := .prefix }}
{{- with .ctx }}
{{- if or (eq .Values.trigger "person") .Values.compare.enabled }}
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
{{- if .Values.compare.enabled }}
---
# The comparison's records: a namespace of their own, gone with compare.enabled.
apiVersion: v1
kind: Namespace
metadata:
  name: {{ .Values.compare.namespace }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {{ $prefix }}:kyverno-background-compare
  namespace: {{ .Values.compare.namespace }}
rules:
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, list, watch, create, update, patch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: {{ $prefix }}:kyverno-background-compare
  namespace: {{ .Values.compare.namespace }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: {{ $prefix }}:kyverno-background-compare
subjects:
  - kind: ServiceAccount
    name: {{ .Values.kyvernoRbac.backgroundControllerServiceAccount.name }}
    namespace: {{ .Values.kyvernoRbac.backgroundControllerServiceAccount.namespace }}
{{- end }}
{{- end }}
{{- end -}}

{{- /*
The relabel job (relabel.mode): see files/relabel.py. Nothing is rendered while it is off.
(dict "ctx" . "prefix" <name prefix> "objects" "areas"|"layouts" "policies" <names> "namespace" <"" = cluster-wide> "read" <rules> "write" <rules>)
"write" is granted in mode apply only. Kubernetes lets an account change a Role, even only its labels, if it holds every right in that
Role: "write" therefore carries those rights too. So that the job can use none of them, an admission policy comes with it: whatever its
account holds, it may only change the trigger labels of an object; every other change, every create and every delete is refused.
Helm creates kinds it doesn't know, this one included, after the Job: the program waits until the policy answers before it writes.
*/ -}}
{{- define "sign-in-trigger.relabelJob" -}}
{{- $a := . }}
{{- with .ctx }}
{{- if ne .Values.relabel.mode "off" }}
{{- $r := .Values.relabel }}
{{- $script := .Files.Get "files/relabel.py" }}
{{- $sa := printf "%s-relabel" $a.prefix }}
{{- $compare := and .Values.compare.enabled (eq $r.mode "report") }}
{{- $rules := $a.read }}
{{- if eq $r.mode "apply" }}{{ $rules = concat $a.read $a.write }}{{ end }}
{{- $grants := list (dict "name" $sa "namespace" $a.namespace "rules" $rules) }}
{{- if eq $r.target "person" }}
{{- $grants = append $grants (dict "name" (printf "%s-people" $sa) "namespace" .Values.person.namespace "rules" (list (dict "apiGroups" (list "person.authn.krateo.io") "resources" (list "people") "verbs" (list "get" "list")))) }}
{{- else }}
{{- /* The way back needs the uid of each session Secret, by name. */}}
{{- $grants = append $grants (dict "name" (printf "%s-sessions" $sa) "namespace" "krateo-system" "rules" (list (dict "apiGroups" (list "") "resources" (list "secrets") "verbs" (list "get")))) }}
{{- end }}
{{- if $compare }}
{{- $grants = append $grants (dict "name" (printf "%s-compare" $sa) "namespace" .Values.compare.namespace "rules" (list (dict "apiGroups" (list "") "resources" (list "configmaps") "verbs" (list "get" "list")))) }}
{{- end }}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ $sa }}
  namespace: {{ .Release.Namespace }}
{{- range $g := $grants }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: {{ ternary "Role" "ClusterRole" (ne $g.namespace "") }}
metadata:
  name: {{ $g.name }}
  {{- with $g.namespace }}
  namespace: {{ . }}
  {{- end }}
rules:
{{- range $g.rules }}
  - {{ toJson . }}
{{- end }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: {{ ternary "RoleBinding" "ClusterRoleBinding" (ne $g.namespace "") }}
metadata:
  name: {{ $g.name }}
  {{- with $g.namespace }}
  namespace: {{ . }}
  {{- end }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: {{ ternary "Role" "ClusterRole" (ne $g.namespace "") }}
  name: {{ $g.name }}
subjects:
  - kind: ServiceAccount
    name: {{ $sa }}
    namespace: {{ $.ctx.Release.Namespace }}
{{- end }}
{{- if eq $r.mode "apply" }}
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: {{ $sa }}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: ["*"]
        apiVersions: ["*"]
        operations: ["*"]
        resources: ["*/*"]
  matchConditions:
    - name: the-relabel-job
      expression: request.userInfo.username == {{ printf "system:serviceaccount:%s:%s" .Release.Namespace $sa | quote }}
  validations:
    - expression: request.operation == "UPDATE"
      message: "the relabel job only changes existing objects"
    - expression: >-
        request.operation != "UPDATE" ||
        (object.all(k, k == "metadata" || (k in oldObject && object[k] == oldObject[k])) && oldObject.all(k, k in object) &&
         object.metadata.?annotations == oldObject.metadata.?annotations && object.metadata.?finalizers == oldObject.metadata.?finalizers &&
         object.metadata.?ownerReferences == oldObject.metadata.?ownerReferences)
      message: "the relabel job changes labels only"
    - expression: >-
        request.operation != "UPDATE" ||
        (object.metadata.?labels.orValue({}).all(k, k.startsWith("generate.kyverno.io/trigger-") ||
           oldObject.metadata.?labels[?k] == object.metadata.?labels[?k]) &&
         oldObject.metadata.?labels.orValue({}).all(k, k.startsWith("generate.kyverno.io/trigger-") ||
           oldObject.metadata.?labels[?k] == object.metadata.?labels[?k]))
      message: "the relabel job changes the labels generate.kyverno.io/trigger-* only"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: {{ $sa }}
spec:
  policyName: {{ $sa }}
  validationActions: ["Deny"]
{{- end }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ $sa }}
  namespace: {{ .Release.Namespace }}
data:
  relabel.py: |
{{ $script | indent 4 }}
---
apiVersion: batch/v1
kind: Job
metadata:
  # A Job can't be changed: a new setting, a new program or a higher relabel.run is a new Job.
  name: {{ $sa }}-{{ $r.mode }}-{{ list $r .Values.person .Values.compare $script | toJson | sha256sum | trunc 8 }}
  namespace: {{ .Release.Namespace }}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 1800
  template:
    spec:
      restartPolicy: Never
      serviceAccountName: {{ $sa }}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: relabel
          image: {{ $r.image | quote }}
          command: ["python3", "/scripts/relabel.py"]
          env:
            - { name: HOME, value: /tmp }
            - { name: PYTHONUNBUFFERED, value: "1" }
            - { name: MODE, value: {{ $r.mode | quote }} }
            - { name: TARGET, value: {{ $r.target | quote }} }
            - { name: OBJECTS, value: {{ $a.objects | quote }} }
            - { name: POLICIES, value: {{ join "," $a.policies | quote }} }
            - { name: LAYOUTS_NAMESPACE, value: {{ $a.namespace | quote }} }
            - { name: PEOPLE_NAMESPACE, value: {{ .Values.person.namespace | quote }} }
            - { name: COMPARE_NAMESPACE, value: {{ ternary .Values.compare.namespace "" $compare | quote }} }
          resources:
            requests: { cpu: 50m, memory: 128Mi }
            limits: { memory: 512Mi }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: scripts, mountPath: /scripts }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - name: scripts
          configMap: { name: {{ $sa }} }
        - name: tmp
          emptyDir: {}
{{- end }}
{{- end }}
{{- end -}}
