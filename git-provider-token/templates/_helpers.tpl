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
{{- $_ = required "tokenStoreName is required: the ClusterSecretStore tenants read the token through" $v.tokenStoreName -}}
{{- if and $v.tenantStore.enabled (hasKey ($v.permissions | default dict) "organization_custom_properties") -}}
{{- fail "permissions.organization_custom_properties may only be set with tenantStore.enabled=false: an organization-level permission must never be served to tenants" -}}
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
