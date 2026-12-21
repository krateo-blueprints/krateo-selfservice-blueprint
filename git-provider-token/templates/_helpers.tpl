{{/* Every identifier is required: no defaults, the render names what is missing. */}}
{{/*
Two forms, never both:
  - the original top-level form (tokenSecretName, tokenStoreName, permissions, tenantStore): ONE token;
  - `tokens`: a list, one token per entry, each with its own Secret, generator and (optionally) tenant store.
The App (github.*) and its private key (privateKeyStore.*) and the refresh intervals are shared by all entries; each entry reads the key
into a Secret of its own (<secretName>-app-key), so a namespaced generator resolves it in this namespace as before.
*/}}
{{- define "git-provider-token.cfg" -}}
{{- $v := .Values -}}
{{- $ks := $v.privateKeyStore | default dict -}}
{{- $gh := $v.github | default dict -}}
{{- $_ := required "privateKeyStore.name is required: the ClusterSecretStore (Google Secret Manager) the App's private key is read through" $ks.name -}}
{{- $_ = required "privateKeyStore.remoteKey is required: the Secret Manager secret that holds the App's private key" $ks.remoteKey -}}
{{- $_ = required "github.appID is required: the GitHub App's ID" $gh.appID -}}
{{- $_ = required "github.installID is required: the App's installation ID on the organization" $gh.installID -}}
{{- if $v.tokens -}}
{{- /* the list form: the top-level single-token values must not be set */ -}}
{{- if or $v.tokenSecretName $v.tokenStoreName -}}
{{- fail "tokens and the top-level tokenSecretName / tokenStoreName are two forms of the same thing: set one of them, not both" -}}
{{- end -}}
{{- if not (deepEqual ($v.permissions | default dict) (dict "administration" "write" "metadata" "read")) -}}
{{- fail "with tokens, permissions is set per entry (tokens[].permissions); the top-level permissions must stay at its default" -}}
{{- end -}}
{{- if not (eq ($v.tenantStore | default dict).enabled true) -}}
{{- fail "with tokens, tenantStore is set per entry (tokens[].tenantStore.enabled); the top-level tenantStore must stay at its default" -}}
{{- end -}}
{{- else -}}
{{- $_ = required "tokenSecretName is required: the Secret the minted token is kept in" $v.tokenSecretName -}}
{{- $_ = required "tokenStoreName is required: the ClusterSecretStore tenants read the token through" $v.tokenStoreName -}}
{{- if and $v.tenantStore.enabled (hasKey ($v.permissions | default dict) "organization_custom_properties") -}}
{{- fail "permissions.organization_custom_properties may only be set with tenantStore.enabled=false: an organization-level permission must never be served to tenants" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{/* The tokens to render, as a JSON list of {name, secretName, storeName, permissions, store}: the one top-level token, or the entries of `tokens`. */}}
{{- define "git-provider-token.entries" -}}
{{- $v := .Values -}}
{{- $out := list -}}
{{- if $v.tokens -}}
{{- $names := dict -}}{{- $secrets := dict -}}{{- $stores := dict -}}{{- $es := dict -}}
{{- range $i, $t := $v.tokens -}}
{{- $label := printf "tokens[%d] (%s)" $i ($t.name | default "?") -}}
{{- $_ := required (printf "tokens[%d].name is required" $i) $t.name -}}
{{- $_ = required (printf "%s: secretName is required: the Secret the minted token is kept in" $label) $t.secretName -}}
{{- $store := true -}}
{{- if $t.tenantStore -}}{{- if hasKey $t.tenantStore "enabled" -}}{{- $store = $t.tenantStore.enabled -}}{{- end -}}{{- end -}}
{{- $perms := $t.permissions | default (dict "administration" "write" "metadata" "read") -}}
{{- if and $store (hasKey $perms "organization_custom_properties") -}}
{{- fail (printf "%s: permissions.organization_custom_properties may only be set with tenantStore.enabled=false: an organization-level permission must never be served to tenants" $label) -}}
{{- end -}}
{{- if $store -}}{{- $_ = required (printf "%s: storeName is required with tenantStore.enabled: the ClusterSecretStore tenants read the token through" $label) $t.storeName -}}{{- end -}}
{{- if hasKey $names $t.name -}}{{- fail (printf "tokens: the name %q is used twice" $t.name) -}}{{- end -}}
{{- $_ = set $names $t.name true -}}
{{- if hasKey $secrets $t.secretName -}}{{- fail (printf "tokens: the secretName %q is used twice" $t.secretName) -}}{{- end -}}
{{- $_ = set $secrets $t.secretName true -}}
{{- /* every ExternalSecret (and so every Secret) of the release: the token and its app key. One entry's token must not be another's app key. */ -}}
{{- range $n := (list $t.secretName (printf "%s-app-key" $t.secretName)) -}}
{{- if hasKey $es $n -}}{{- fail (printf "tokens: the object name %q is produced twice (a secretName must not equal another entry's secretName plus -app-key)" $n) -}}{{- end -}}
{{- $_ := set $es $n true -}}
{{- end -}}
{{- if $store -}}
{{- if hasKey $stores $t.storeName -}}{{- fail (printf "tokens: the storeName %q is used twice" $t.storeName) -}}{{- end -}}
{{- $_ = set $stores $t.storeName true -}}
{{- end -}}
{{- $out = append $out (dict "name" $t.name "secretName" $t.secretName "storeName" ($t.storeName | default "") "permissions" $perms "store" $store) -}}
{{- end -}}
{{- else -}}
{{- $out = append $out (dict "name" "" "secretName" $v.tokenSecretName "storeName" $v.tokenStoreName "permissions" ($v.permissions | default dict) "store" $v.tenantStore.enabled) -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}
{{- define "git-provider-token.keySecret" -}}{{ printf "%s-app-key" . }}{{- end -}}
{{- define "git-provider-token.generator" -}}{{ printf "%s-generator" . }}{{- end -}}
{{- define "git-provider-token.reader" -}}{{ printf "%s-reader" . }}{{- end -}}
{{/* labels for the release (root context) */}}
{{- define "git-provider-token.labels" -}}
app.kubernetes.io/name: git-provider-token
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
{{/* labels for one token: the release's, plus the entry's name for the list form (the original form's labels are unchanged) */}}
{{- define "git-provider-token.entryLabels" -}}
{{ include "git-provider-token.labels" .root }}
{{- if .e.name }}
app.kubernetes.io/component: {{ .e.name }}
{{- end }}
{{- end -}}
