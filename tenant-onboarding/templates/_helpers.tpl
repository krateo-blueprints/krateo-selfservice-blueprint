{{/*
The legacy policy and this one must never run together (docs/tenant-onboarding.md, §3).
lookup returns an empty map under `helm template` and when the object is absent.
*/}}
{{- define "tenant-onboarding.guard" -}}
{{- if and .Values.enabled .Values.refuseWhileLegacyPolicyExists -}}
{{- if (lookup "kyverno.io/v1" "ClusterPolicy" "" "tenant-namespace-on-login") -}}
{{- fail "tenant-onboarding: ClusterPolicy tenant-namespace-on-login still exists. Hand over first (docs/tenant-onboarding.md, §3): orphan its rules, delete it, then enable this chart." -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* "true" unless resourceQuota.etcdSurge.enabled is set to false (a plain `default true` would turn false back into true). */}}
{{- define "tenant-onboarding.surge" -}}
{{- $s := (.Values.resourceQuota.etcdSurge | default dict) -}}
{{- if or (not (hasKey $s "enabled")) $s.enabled -}}true{{- end -}}
{{- end -}}

{{/*
CEL for what ONE surge pod of an etcd child's control plane adds to the quota (d is its Deployment).
Takes (dict "key" "cpu"|"memory" "default" <the LimitRange default for that key> "max" <the cap>),
or the same with "raw" true and no "max" for the pod's own request before the cap.

The surge pod is a copy of the control plane's own pod template (vcluster rolls the Deployment
with maxSurge 1, maxUnavailable 0), so the size is READ from that Deployment: the chart that sets
the control plane's requests is the only place the figure lives. Per pod, as Kubernetes accounts
it: the larger of the sum of the containers and the largest init container. A container that sets
no request is charged the LimitRange default, as admission would. The result is then capped at
resourceQuota.etcdSurge.max (capOf, the one place the cap is derived), so that no Deployment,
however it came to be, can add more than that to a quota. cpu is counted in millicores, memory in
bytes.

Rounding: a float times 1000 can land just under the integer, and int() truncates (measured with
the kyverno CLI 1.19.2: 4007m read as 4006, 32300m as 32299). CPU quantities are millicore-precise,
so rounding to the nearest is exact. It is done ONCE per pod, after summing the containers' floats
and taking the init maximum, not once per container: the float error of a sum of n terms is
negligible next to 0.5, so the pod's result does not depend on how many containers it has.
*/}}
{{- define "tenant-onboarding.podRequest" -}}
{{- $scale := ternary "1000.0" "1.0" (eq .key "cpu") -}}
{{- $one := printf "quantity(c.?resources.requests.?%s.orValue(%s)).asApproximateFloat() * %s" .key (.default | toJson) $scale -}}
{{- $raw := printf "int([d.spec.template.spec.containers.map(c, %s).sum(), (d.spec.template.spec.?initContainers.orValue([]).map(c, %s) + [0.0]).max()].max() + 0.5)" $one $one -}}
{{- if .raw -}}
{{ $raw }}
{{- else -}}
[{{ $raw }}, {{ include "tenant-onboarding.capOf" (dict "key" .key "max" .max) }}].min()
{{- end -}}
{{- end -}}

{{/*
One quota resource's value as CEL (a string). Takes (dict "overrides" <resourceQuota.overrides> "key" <resource>
"lit" <the default, as a JSON literal>). With no override naming this resource it is the default literal,
character for character. Otherwise it is a lookup of the namespace being generated (variables.ns) in a map
literal of the overrides that name this resource, falling back to the default: `{"tenant-example": "32Gi"}[?variables.ns].orValue("24Gi")`.
The result stands wherever the default literal stood, so the etcd surge is added on top of it.
*/}}
{{- define "tenant-onboarding.perNamespace" -}}
{{- $entries := list -}}
{{- range $ns, $o := .overrides -}}
{{- if hasKey $o $.key -}}
{{- $entries = append $entries (printf "%s: %s" ($ns | toJson) (index $o $.key | toJson)) -}}
{{- end -}}
{{- end -}}
{{- if $entries -}}
{ {{- join ", " $entries -}} }[?variables.ns].orValue({{ .lit }})
{{- else -}}
{{ .lit }}
{{- end -}}
{{- end -}}

{{/*
The quota's `hard` map, as a CEL map literal. While the surge is on, three keys carry room for the
surge pod of a control plane's rollout on top of the value from values: requests.cpu, requests.memory
and pods. The room is there from the start (resourceQuota.etcdSurge.reserve, one control plane), so it
does not depend on the control plane existing yet; with etcd children it is what their pods ask for
(one per child), never less than the reserve. Every other key is untouched, and a key that values do
not set is not added. With the surge off every entry is the literal from values.
*/}}
{{- define "tenant-onboarding.hard" -}}
{{- $surge := include "tenant-onboarding.surge" . -}}
{
{{- $first := true -}}
{{- range $k, $v := .Values.resourceQuota.hard -}}
{{- if not $first }}, {{ end }}{{ $first = false }}
{{- $lit := include "tenant-onboarding.perNamespace" (dict "overrides" ($.Values.resourceQuota.overrides | default dict) "key" $k "lit" ($v | toJson)) -}}
{{- if and $surge (eq $k "requests.cpu") -}}
{{ $k | quote }}: string(int(quantity({{ $lit }}).asApproximateFloat() * 1000.0 + 0.5) + variables.etcdSurgeCpu) + "m"
{{- else if and $surge (eq $k "requests.memory") -}}
{{ $k | quote }}: string(int(quantity({{ $lit }}).asApproximateFloat()) + variables.etcdSurgeMemory)
{{- else if and $surge (eq $k "pods") -}}
{{ $k | quote }}: string(int({{ $lit }}) + [variables.etcdChildren, 1].max())
{{- else -}}
{{ $k | quote }}: {{ $lit }}
{{- end -}}
{{- end -}}
}
{{- end -}}

{{/* The cap as CEL, in the unit podRequest counts in (millicores, bytes). */}}
{{- define "tenant-onboarding.capOf" -}}
int(quantity({{ .max | toJson }}).asApproximateFloat() * {{ ternary "1000.0" "1.0" (eq .key "cpu") }} + 0.5)
{{- end -}}

{{/*
The quota's metadata. With no etcd child it is name and namespace only; with one it also carries the
annotation krateo.io/etcd-surge, one entry per counted child and per uncounted pair
(docs/tenant-onboarding.md).
*/}}
{{- define "tenant-onboarding.quotaMeta" -}}
{{- if include "tenant-onboarding.surge" . -}}
variables.etcdSurgeReport == "" ? {"name": dyn("tenant-quota"), "namespace": dyn(variables.ns)} : {"name": dyn("tenant-quota"), "namespace": dyn(variables.ns), "annotations": dyn({"krateo.io/etcd-surge": variables.etcdSurgeReport})}
{{- else -}}
{"name": dyn("tenant-quota"), "namespace": dyn(variables.ns)}
{{- end -}}
{{- end -}}

{{/*
The tenant Role's rules as JSON: role.rules, then ONE rule granting the composition WRITE verbs on exactly the
resources in tenantRole.compositionResources (the read verbs on every composition kind are in role.rules).
*/}}
{{- define "tenant-onboarding.roleRules" -}}
{{- $write := dict "apiGroups" (list "composition.krateo.io") "resources" .Values.tenantRole.compositionResources "verbs" (list "create" "update" "patch" "delete") -}}
{{- concat .Values.role.rules (list $write) | toJson -}}
{{- end -}}

{{- /* true when tenancy.word is "organization", empty for "tenant"; any other word is refused here too (the schema does it, this holds without it). */ -}}
{{- define "tenant-onboarding.org" -}}
{{- $w := ((.Values.tenancy | default dict).word | default "tenant") -}}
{{- if not (has $w (list "tenant" "organization")) -}}
{{- fail "tenancy.word must be \"tenant\" or \"organization\"" -}}
{{- end -}}
{{- if eq $w "organization" }}true{{ end -}}
{{- end -}}

{{- /* A whole sentence in the owner's word: the first text for "tenant", the second for "organization" (tenancy.word). */ -}}
{{- define "tenant-onboarding.say" -}}
{{- if include "tenant-onboarding.org" (first .) }}{{ index . 2 }}{{ else }}{{ index . 1 }}{{ end -}}
{{- end -}}

{{- /* The exact username as CEL, by trigger (the argument: true = Person). */ -}}
{{- define "tenant-onboarding.username" -}}
{{- if . }}object.spec.username{{ else }}object.metadata.annotations["authn.krateo.io/username"]{{ end -}}
{{- end -}}

{{- /* The groups of the person's sign-in as a CEL list, by trigger (true = Person). */ -}}
{{- define "tenant-onboarding.groups" -}}
{{- if . }}object.?status.issuedGroups.orValue([]){{ else }}object.metadata.?annotations[?"authn.krateo.io/groups"].orValue("").split("\n"){{ end -}}
{{- end -}}

{{- /* Is this a trigger at all. The comparison keeps these as they are: without them no record could be written either. */ -}}
{{- define "tenant-onboarding.triggerConditions" -}}
{{- if . -}}
# Blocked, Reserved, a machine or a missing status: not evaluated, so whatever exists stays as it is.
- name: is-active
  expression: object.?status.state.orValue("") == "Active"
- name: is-human
  expression: object.?status.principal.orValue("") == "human"
{{- else -}}
# Implies the name ends in -clientconfig, so step-up Secrets (-clientconfig-stepup) and any
# other Secret never match.
- name: is-canonical
  expression: >-
    object.metadata.?annotations[?"authn.krateo.io/username"].orValue("") != "" &&
    object.metadata.name == object.metadata.annotations["authn.krateo.io/username"] + "-clientconfig"
# Kyverno 1.19.2 stamps every generated object with the label generate.kyverno.io/trigger-name
# = the Secret's name, untruncated (pkg/cel/libs/context.go:418). A label value is at most 63
# characters, so a trigger named over 63 (a username over 50) fails EVERY write, and its update
# request retries forever. Skip it cleanly instead: such a user gets no tenant (fail-closed).
- name: trigger-name-fits-a-label
  expression: size(object.metadata.name) <= 63
{{- end -}}
{{- end -}}

{{- /* A Person object that keeps only the username of a deleted account. */ -}}
{{- define "tenant-onboarding.retired" -}}
(object.?status.state.orValue("") == "Blocked" && object.?status.retiredAt.orValue("") != "")
{{- end -}}

{{- /* The labels of the person's namespace. A label holds at most 63 characters; the annotation krateo.io/tenant-username always has the whole name. */ -}}
{{- define "tenant-onboarding.nsLabels" -}}
size(variables.user) <= 63
                ? {{ "{" }}{{ .Values.tenantMark.label | quote }}: {{ .Values.tenantMark.value | quote }}, "krateo.io/tenant-user": variables.user}
                : {{ "{" }}{{ .Values.tenantMark.label | quote }}: {{ .Values.tenantMark.value | quote }}}
{{- end -}}

{{- /* Who is onboarded, the same for both triggers: (dict "ctx" . "person" <true = Person>). */ -}}
{{- define "tenant-onboarding.conditions" -}}
{{- $user := include "tenant-onboarding.username" .person -}}
- name: is-tenant
  expression: >-
    {{ include "tenant-onboarding.groups" .person }}
    .exists(g, g in {{ .ctx.Values.tenantGroups | toJson }})
- name: label-is-bounded
  expression: >-
    object.metadata.labels["authn.krateo.io/username-label"].matches("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$") &&
    size(object.metadata.labels["authn.krateo.io/username-label"]) <= 56
- name: plain-label-is-the-username
  expression: >-
    !({{ $user }}.matches("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$") &&
      size({{ $user }}) <= 56 &&
      !{{ $user }}.contains("--")) ||
    object.metadata.labels["authn.krateo.io/username-label"] == {{ $user }}
{{- end -}}

{{- /*
The one place that says "this person gets nothing new". Variables for the policy, in order; needs `user` (the username) and
`existing` (the person's namespace, null when it does not exist) defined before it, and the trigger as `object`:
(dict "ctx" . "person" <true = a Person object, false = the session Secret>).
Two sources, either one is enough:
  - ledger: an entry for the person in <noAccess.ledger.namespace>/<noAccess.ledger.configMap> (the trial ledger). The key is the
    username: a Person object states it, and for a Secret it is the
    same expression tenant-trial-relogin uses: the Secret's name without "-clientconfig", which for a canonical Secret (the only
    kind this policy matches) is the username. Administrators (the groups of the annotation, with or without the slash) are exempt,
    by the same expression as the trial clean-up. A missing ledger, a ledger without data, an entry with an EMPTY value and a person
    without an entry all allow. A non-empty value of any kind (also one that is not a time) is an entry. A ledger that cannot be read
    fails the evaluation: Kyverno then generates and changes NOTHING on that run (a person who has it keeps it; nobody new gets it)
    and the next sign-in or scan retries.
  - mark: label identity.krateo.io/access=none on the person's namespace.
    Any other value, or no label, is access.
A third source later (authn's Person object, state Blocked) is one more variable and one more `||` in `noAccess`, here only.
*/ -}}
{{- define "tenant-onboarding.noAccessVariables" -}}
{{- $person := .person -}}
{{- with .ctx -}}
- name: ledger
  expression: {{ printf "dyn(resource.Get(\"v1\", \"configmaps\", %s, %s))" (.Values.noAccess.ledger.namespace | toJson) (.Values.noAccess.ledger.configMap | toJson) | quote }}
- name: ledgered
  expression: >-
    dyn(variables.ledger).?data[?{{ if $person }}variables.user{{ else }}object.metadata.name.substring(0, size(object.metadata.name) - size("-clientconfig")){{ end }}].orValue("") != ""
- name: ledgerExempt
  expression: >-
    {{ include "tenant-onboarding.groups" $person }}
    .exists(g, (g.startsWith("/") ? g.substring(1) : g) in {{ $ag := list }}{{ range .Values.noAccess.ledger.adminGroups }}{{ $ag = append $ag (trimPrefix "/" .) }}{{ end }}{{ $ag | toJson }})
- name: marked
  expression: >-
    variables.existing != null &&
    dyn(variables.existing).?metadata.labels[?"identity.krateo.io/access"].orValue("") == "none"
- name: noAccess
  expression: (variables.ledgered && !variables.ledgerExempt) || variables.marked
{{- end -}}
{{- end -}}

{{- /*
The annotations of the person's namespace: the owner's name, and the account's issuer and subject id once known (a different pair is not
written, only marked). The argument is more key/value pairs for every map literal (empty at defaults).
*/}}
{{- define "tenant-onboarding.nsAnnotations" -}}
size(variables.pair) == 2 ? (variables.conflict ? {"krateo.io/tenant-username": variables.user, "krateo.io/tenant-account-issuer": variables.pair[0], "krateo.io/tenant-account-id": variables.pair[1], "krateo.io/tenant-account-conflict": "true"{{ . }}} : {"krateo.io/tenant-username": variables.user, "krateo.io/tenant-account-issuer": variables.pair[0], "krateo.io/tenant-account-id": variables.pair[1]{{ . }}}) : {"krateo.io/tenant-username": variables.user{{ . }}}
{{- end }}
