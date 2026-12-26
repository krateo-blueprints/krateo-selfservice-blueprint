{{/* Every identifier is required: no defaults, the render names what is missing. */}}
{{- define "git-provider-token.cfg" -}}
{{- $v := .Values -}}
{{- $ks := $v.privateKeyStore | default dict -}}
{{- $gh := $v.github | default dict -}}
{{- $_ := required "privateKeyStore.name is required: the ClusterSecretStore (Google Secret Manager) the App's private key is read through" $ks.name -}}
{{- $_ = required "privateKeyStore.remoteKey is required: the Secret Manager secret that holds the App's private key" $ks.remoteKey -}}
{{- $_ = required "github.appID is required: the GitHub App's ID" $gh.appID -}}
{{- $_ = required "github.installID is required: the App's installation ID on the organization" $gh.installID -}}
{{- $_ = required "tokenSecretName is required: the Secret the minted token is kept in" $v.tokenSecretName -}}
{{- $seen := dict -}}
{{- range $v.additionalTokens | default list -}}
{{- $_ = required "additionalTokens: every entry needs secretName, the Secret its token is kept in" .secretName -}}
{{- if not .permissions -}}
{{- fail "additionalTokens: every entry needs permissions, written out in full (accepted: administration, metadata, contents, workflows, pull_requests); there is no default" -}}
{{- end -}}
{{- if eq .secretName $v.tokenSecretName -}}
{{- fail "additionalTokens: a secretName must not equal tokenSecretName: the first token is not widened and tenants never read these Secrets" -}}
{{- end -}}
{{- if eq .secretName (printf "%s-app-key" $v.tokenSecretName) -}}
{{- fail "additionalTokens: a secretName must not equal the name of the private key Secret" -}}
{{- end -}}
{{- if hasKey $seen .secretName -}}
{{- fail "additionalTokens: a secretName is used twice" -}}
{{- end -}}
{{- $_ = set $seen .secretName true -}}
{{- end -}}
{{- if $v.tenantStore.enabled -}}
{{- $_ = required "tokenStoreName is required: the ClusterSecretStore tenants read the token through (not needed with tenantStore.enabled=false, which renders no store)" $v.tokenStoreName -}}
{{- end -}}
{{- if and $v.tenantStore.enabled (hasKey ($v.permissions | default dict) "organization_custom_properties") -}}
{{- fail "permissions.organization_custom_properties may only be set with tenantStore.enabled=false: an organization-level permission must never be served to tenants" -}}
{{- end -}}
{{- range $p := list "contents" "pull_requests" "workflows" -}}
{{- if and $v.tenantStore.enabled (hasKey ($v.permissions | default dict) $p) -}}
{{- fail (printf "permissions.%s may only be set with tenantStore.enabled=false: a token served to tenants never holds it" $p) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{/* The permissions the installation token is narrowed to.
     tenantStore.enabled=true (the token is served to tenants): the defaults administration=write, metadata=read, with anything set under
     `permissions` laid over them. tenantStore.enabled=false (a parent-only token): NO default at all. Every permission is named, because
     "unset the default with null" does not survive the API server (a Composition's CRD drops a null, and the default would come back). */}}
{{- define "git-provider-token.permissions" -}}
{{- $set := .Values.permissions | default dict -}}
{{- if .Values.tenantStore.enabled -}}
{{- toYaml (merge (deepCopy $set) (dict "administration" "write" "metadata" "read")) -}}
{{- else -}}
{{- if not $set -}}
{{- fail "permissions is required with tenantStore.enabled=false: name every permission the parent-only token holds (for example metadata: read and organization_custom_properties: admin). There is no default, and a null does not unset one in a Composition" -}}
{{- end -}}
{{- toYaml $set -}}
{{- end -}}
{{- end -}}
{{- define "git-provider-token.keySecret" -}}{{ printf "%s-app-key" .Values.tokenSecretName }}{{- end -}}
{{- define "git-provider-token.generator" -}}{{ printf "%s-generator" .Values.tokenSecretName }}{{- end -}}
{{- define "git-provider-token.reader" -}}{{ printf "%s-reader" .Values.tokenSecretName }}{{- end -}}
{{- define "git-provider-token.labels" -}}
app.kubernetes.io/name: git-provider-token
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/* The labels of every Secret this chart has External Secrets write (the App's key, the first token, each additional one). The mark
     git.krateo.io/credential says what the Secret is: selfservice-krateo refuses to copy a marked Secret as a registry pull credential. */}}
{{- define "git-provider-token.secretLabels" -}}
{{ include "git-provider-token.labels" . }}
git.krateo.io/credential: "true"
{{- end -}}

{{/* The Git server(s) the token is for (git.krateo.io/server-host on the token Secret). Checked here as well as in the schema, with a fixed text that
     never repeats the value. It must equal the platform key git-provider-server-host of krateo-system/selfservice-platform (absent = github.com), which
     is what every customer's copy of the token is annotated with: when the ConfigMap exists and the two differ, the render stops, so the two cannot
     differ unnoticed (the composition is not Ready and says why at its next pass). No ConfigMap (a standalone install): no comparison. */}}
{{- define "git-provider-token.serverHost" -}}
{{- $h := .Values.serverHost | default "github.com" -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*(:[0-9]{1,5})?(,[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*(:[0-9]{1,5})?)*$" $h) -}}
{{- fail "serverHost must be exact host names separated by commas with no spaces, lower case, a port only when it is not the default, and no wildcard (for example github.com or git.example.org,git.example.org:8443)" -}}
{{- end -}}
{{- $cm := lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform" -}}
{{- if $cm -}}
{{- $k := (index ($cm.data | default dict) "git-provider-server-host" | default "github.com" | toString | trim) -}}
{{- if ne $k $h -}}
{{- fail "serverHost differs from the platform key git-provider-server-host of the ConfigMap selfservice-platform (an absent key means github.com): set both to the same value, because the customers' copies of the token are annotated from the key and this Secret from serverHost" -}}
{{- end -}}
{{- end -}}
{{- $h -}}
{{- end -}}
