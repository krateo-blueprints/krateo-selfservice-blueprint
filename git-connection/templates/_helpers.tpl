{{- define "git-connection.labels" -}}
app.kubernetes.io/name: git-connection
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "git-connection.observeName" -}}
{{- printf "git-connection-%s-%s" (index . 0) (trunc 8 (sha256sum (printf "%s|%s|%s" (lower (index . 1)) (index . 2) (index . 3)))) -}}
{{- end -}}

{{/*
"yes" when the observed object was read successfully for the spec it has NOW. The generator writes status.observedGeneration only
after a completely successful pass, together with Ready=True; until the next successful pass after a change, Ready=True and the old
values stay visible. So all of it is needed: Ready True, and status.observedGeneration equal to metadata.generation (absent = no).
"Found, but differs" (Ready False, ResourceNotUpToDate) writes no mark and therefore does not count.
*/}}
{{- define "git-connection.read" -}}
{{- $gen := ((.metadata | default dict).generation) -}}
{{- $seen := ((.status | default dict).observedGeneration) -}}
{{- if and $gen $seen (eq (int64 $gen) (int64 $seen)) -}}
{{-   range (((.status | default dict).conditions) | default list) -}}
{{-     if and (eq .type "Ready") (eq .status "True") -}}yes{{- end -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
The whole decision, as JSON. Every lookup answers "nothing" for a missing object AND in a render without a cluster, so "nothing" is
only ever read as "not proven": it never takes away what the record says exists. A lookup that is refused fails the render by itself.
*/}}
{{- define "git-connection.state" -}}
{{- $ns := .Release.Namespace -}}
{{/*  Once confirmed, the release keeps its first namespace: another one typed later is refused and the first one stays as it was. */}}
{{- $asked := .Values.customerNamespace | default "" -}}
{{- $pin := (lookup "v1" "ConfigMap" $ns (printf "git-connection-release-%s" .Release.Name)).data | default dict -}}
{{- $cn := $pin.customerNamespace | default $asked -}}
{{- $gh := .Values.github | default dict -}}
{{- $org := $gh.organization | default "" | toString -}}
{{- $inst := $gh.installationID | default "" | toString -}}
{{- $challenge := $gh.challenge | default "" | toString -}}
{{- $s := dict "state" "Waiting" "reason" "" "namespace" $cn "base" (printf "git-connection-%s" $cn) "observe" (list) "token" false "store" false "record" (dict) "recordName" "" "use" (dict) "typed" (dict "organization" $org "installationID" $inst "challenge" $challenge) "app" (dict) -}}
{{- $app := (lookup "v1" "ConfigMap" $ns "git-connection-platform").data | default dict -}}
{{/*  One bare host name, or absent (github.com). Anything else stops the render, so nothing of an existing connection changes. The value is not repeated. */}}
{{- if and $app.serverHost (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" ($app.serverHost | toString))) -}}
{{-   fail "key serverHost of the ConfigMap git-connection-platform must be one bare host name in lower case, for example git.example.org: no scheme, port, path, list or wildcard. Leave it out for github.com. Nothing is changed until it is corrected." -}}
{{- end -}}
{{/*  External Secrets' controller: the two keys are optional, the defaults are where the platform installer puts it. */}}
{{- $controller := dict "name" ($app.externalSecretsControllerName | default "external-secrets" | toString) "namespace" ($app.externalSecretsControllerNamespace | default "krateo-system" | toString) -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $controller.name) -}}
{{-   fail "key externalSecretsControllerName of the ConfigMap git-connection-platform must be one name in lower case: the name of the ServiceAccount External Secrets' controller runs as. Nothing is changed until it is corrected." -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $controller.namespace) -}}
{{-   fail "key externalSecretsControllerNamespace of the ConfigMap git-connection-platform must be one name in lower case: the namespace of the ServiceAccount External Secrets' controller runs as. Nothing is changed until it is corrected." -}}
{{- end -}}
{{- $_ := set $s "controller" $controller -}}
{{- $nsObj := lookup "v1" "Namespace" "" $cn -}}
{{- $uid := ((($nsObj | default dict).metadata | default dict).uid) | default "" -}}
{{- if not $cn -}}
{{-   $_ := set $s "reason" "No customer namespace is set." -}}
{{- else if not (and $app.appID $app.keySecretName) -}}
{{-   $_ := set $s "reason" "This platform has no App for customer connections." -}}
{{- else if not $uid -}}
{{-   $_ := set $s "reason" "The customer namespace can't be read or does not exist." -}}
{{- else -}}
{{-   $_ := set $s "app" $app -}}
{{-   $recordName := printf "git-connection-record-%s-%s" $cn (trunc 8 $uid) -}}
{{-   $_ = set $s "recordName" $recordName -}}
{{-   $rec := (lookup "v1" "ConfigMap" $ns $recordName).data | default dict -}}
{{/*  A record counts only for the same namespace object and the same App. */}}
{{-   if not (and (eq ($rec.namespaceUID | default "") $uid) (eq ($rec.appID | default "") ($app.appID | toString))) -}}
{{-     $rec = dict -}}
{{-   end -}}
{{-   $_ = set $s "record" $rec -}}
{{-   $taken := false -}}
{{-   range $kind, $value := dict "namespace" $cn "org" (lower $org) "installation" $inst -}}
{{-     if $value -}}
{{-       $claim := lookup "v1" "ConfigMap" $ns (printf "git-connection-claim-%s-%s" $kind $value) -}}
{{-       if and $claim (ne ((($claim.data) | default dict).release | default "") $.Release.Name) -}}{{- $taken = true -}}{{- end -}}
{{-     end -}}
{{-   end -}}
{{-   $typedOK := and $org $inst $challenge (not $taken) -}}
{{-   $recorded := not (empty $rec.organizationID) -}}
{{/*  Typed values that differ from the record are a new claim: they get their own observation beside the recorded one. */}}
{{-   $differs := and $recorded (or (and $inst (ne $inst ($rec.installationID | default ""))) (and $org (ne (lower $org) (lower ($rec.organization | default "")))) (and $challenge (ne $challenge ($rec.challenge | default "")))) -}}
{{/*  The observe objects are named by what they ask: other values give other objects with an empty status, so a reading made before
        a change (of organization, installation or one-time name) can never count for the new values. */}}
{{-   $recName := "" -}}
{{-   if $recorded -}}{{- $recName = include "git-connection.observeName" (list $cn $rec.organization $rec.installationID $rec.challenge) -}}{{- end -}}
{{-   $typedName := include "git-connection.observeName" (list $cn $org $inst $challenge) -}}
{{-   $sets := list -}}
{{-   if $recorded -}}{{- $sets = append $sets (dict "name" $recName "organization" $rec.organization "installationID" $rec.installationID "challenge" $rec.challenge) -}}{{- end -}}
{{-   if and $typedOK (ne $typedName $recName) (or (not $recorded) $differs) -}}{{- $sets = append $sets (dict "name" $typedName "organization" $org "installationID" $inst "challenge" $challenge) -}}{{- end -}}
{{-   $_ = set $s "observe" $sets -}}
{{/*  Two readings per set, both needed. proof: the definition, read with that installation's own token, ties the token to the
      organization. orgID: the organization's numeric id, which anybody can read and which therefore proves nothing alone. */}}
{{-   $read := dict -}}
{{-   range $set := $sets -}}
{{-     $proof := false -}}
{{-     $orgID := "" -}}
{{/*    A reading counts only by git-connection.read, never by Observed (it stays True after later failures) and never by the status
        fields alone (they keep their old values). The definition must therefore be exactly what the customer is asked to enter. */}}
{{-     $cp := (lookup "github.krateo.io/v2022-11-28" "CustomProperty" $ns $set.name) | default dict -}}
{{-     $st := $cp.status | default dict -}}
{{-     $want := printf "/orgs/%s/properties/schema/%s" $set.organization $set.challenge -}}
{{-     if and (eq (include "git-connection.read" $cp) "yes") (eq ($st.property_name | default "") $set.challenge) (eq ($st.source_type | default "") "organization") (hasSuffix $want ($st.url | default "")) -}}
{{-       $proof = true -}}
{{-     end -}}
{{-     $oi := (lookup "github.krateo.io/v2022-11-28" "OrgInfo" $ns $set.name) | default dict -}}
{{-     $os := $oi.status | default dict -}}
{{-     if and (eq (include "git-connection.read" $oi) "yes") $os.id (eq (lower ($os.login | default "")) (lower $set.organization)) -}}{{- $orgID = $os.id | int64 | toString -}}{{- end -}}
{{-     $_ := set $read $set.name (dict "proof" $proof "orgID" $orgID) -}}
{{-   end -}}
{{-   $base := printf "git-connection-%s" $cn -}}
{{-   $typedRead := get $read $typedName | default (dict "proof" false "orgID" "") -}}
{{-   $proof := $typedRead.proof -}}
{{-   $orgID := $typedRead.orgID -}}
{{-   if $orgID -}}
{{-     $claim := lookup "v1" "ConfigMap" $ns (printf "git-connection-claim-orgid-%s" $orgID) -}}
{{-     if and $claim (ne ((($claim.data) | default dict).release | default "") $.Release.Name) -}}{{- $taken = true -}}{{- end -}}
{{-   end -}}
{{-   $fresh := and $typedOK $proof $orgID (not $taken) .Values.confirmed -}}
{{-   if $recorded -}}
{{/*     Recorded: the record is used, whatever is typed. New values replace it only with a full new proof for the same numeric id. */}}
{{-     $use := dict "organization" $rec.organization "installationID" $rec.installationID "organizationID" $rec.organizationID "challenge" $rec.challenge -}}
{{-     if and $differs $fresh (eq $orgID $rec.organizationID) -}}
{{-       $use = dict "organization" $org "installationID" $inst "organizationID" $orgID "challenge" $challenge -}}
{{-     end -}}
{{-     $_ = set $s "use" $use -}}
{{-   else if $fresh -}}
{{-     $_ = set $s "use" (dict "organization" $org "installationID" $inst "organizationID" $orgID "challenge" $challenge) -}}
{{-   end -}}
{{-   $use := $s.use -}}
{{-   if $use.organizationID -}}
{{-     $_ = set $s "token" true -}}
{{-     $es := lookup "external-secrets.io/v1" "ExternalSecret" $ns (printf "git-connection-%s-token" $cn) -}}
{{-     $ready := false -}}
{{-     range ((($es | default dict).status | default dict).conditions | default list) -}}
{{-       if and (eq .type "Ready") (eq .status "True") -}}{{- $ready = true -}}{{- end -}}
{{-     end -}}
{{-     $had := lookup "external-secrets.io/v1" "ClusterSecretStore" "" $base -}}
{{/*    At every pass, for the recorded values: both readings. One missing is "couldn't be read", never "different" and never "all right". */}}
{{-     $now := get $read $recName | default (dict "proof" false "orgID" "") -}}
{{-     $switched := and $differs $fresh (eq $orgID $rec.organizationID) -}}
{{-     if $switched -}}{{- $now = $typedRead -}}{{- end -}}
{{-     if not $recorded -}}{{- $now = $typedRead -}}{{- end -}}
{{-     $verified := and $now.proof (eq $now.orgID $use.organizationID) -}}
{{/*    An existing store is kept whatever happens; a new one only with a token and both readings. */}}
{{-     $_ = set $s "store" (or (and $ready $verified) (not (empty $had))) -}}
{{-     if and $now.orgID (ne $now.orgID $use.organizationID) -}}
{{-       $_ = set $s "state" "Refused" -}}
{{-       $_ = set $s "reason" "The organization behind this name is not the recorded one. The recorded connection is kept." -}}
{{-     else if $taken -}}
{{-       $_ = set $s "state" "Refused" -}}
{{-       $_ = set $s "reason" "These values belong to another connection. The recorded ones stay in use." -}}
{{-     else if and $differs (not $switched) -}}
{{-       $_ = set $s "state" "Refused" -}}
{{-       $_ = set $s "reason" "The values differ from the recorded ones and have no new proof. The recorded ones stay in use." -}}
{{-     else if and $had (not $ready) -}}
{{-       $_ = set $s "state" "Lost" -}}
{{-       $_ = set $s "reason" "The token can't be renewed: the App was removed or suspended, or GitHub did not answer. Everything is kept." -}}
{{-     else if not $verified -}}
{{-       $_ = set $s "state" "Unverified" -}}
{{-       $_ = set $s "reason" "The organization couldn't be read. What is connected keeps working; only new connections and changes wait. If the one-time entry was removed, the owner creates a new one and it is confirmed again." -}}
{{-     else if $ready -}}
{{-       $_ = set $s "state" "Connected" -}}
{{-     else -}}
{{-       $_ = set $s "reason" "Waiting for the first token." -}}
{{-     end -}}
{{-   else if $taken -}}
{{-     $_ = set $s "state" "Refused" -}}
{{-     $_ = set $s "reason" "This namespace, organization or installation is already used by another connection." -}}
{{-   else if not $typedOK -}}
{{-     $_ = set $s "reason" "Organization, installation ID and one-time name are all needed." -}}
{{-   else if not $proof -}}
{{-     if .Values.confirmed -}}
{{-       $_ = set $s "state" "Refused" -}}
{{-       $_ = set $s "reason" "Confirmed, but the organization has not been proven." -}}
{{-     else -}}
{{-       $_ = set $s "reason" "Waiting for the proof of ownership." -}}
{{-     end -}}
{{-   else if not $orgID -}}
{{-     $_ = set $s "reason" "Waiting for the organization's numeric id." -}}
{{-   else -}}
{{-     $_ = set $s "reason" "Proven. Waiting for the administrator's confirmation." -}}
{{-   end -}}
{{- end -}}
{{- if and $pin.customerNamespace (ne $asked $cn) -}}
{{-   $_ := set $s "state" "Refused" -}}
{{-   $_ = set $s "reason" "The customer namespace of a confirmed connection can't be changed. The first one stays connected." -}}
{{- end -}}
{{- if and .Values.disconnect $s.record.organizationID -}}
{{-   $check := (lookup "v1" "ConfigMap" $ns (printf "git-connection-disconnect-%s" .Release.Name)) | default dict -}}
{{-   $_ := set $s "state" "Disconnecting" -}}
{{-   $_ = set $s "reason" ((($check.data) | default dict).reason | default "Waiting for the check.") -}}
{{- end -}}
{{- toJson $s -}}
{{- end -}}
