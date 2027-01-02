{{/*
The state of the OpenStack console's client, as four short strings and nothing else, for the one report that checks it
(selfservice-status reads it into status.console). Emits JSON, or nothing when this tenant has no OpenStack sign-in through the
platform's Keycloak. It reads the live KeycloakClient objects of the release namespace (a collection read, like the other lookups here)
and copies out ONLY these values; no other field of any client is ever put in the output.

  clientId   the client id this chart computed for the tenant (selfservice-krateo.openstackSso): the ONE place the name is made.
  found      "yes": exactly one client carries the label krateo.io/console-client=keystone in this namespace and its spec.clientId is clientId.
             "none": no client carries the label (also the first render, before the client exists, and a cluster without the kind).
             "many": more than one carries it. "mismatch": one carries it and its spec.clientId is another. The label only FINDS the
             client, it proves nothing: somebody with write access in the namespace could set it. The former value `horizon` is still found, for
             one version: a client that has not been rendered again since the update carries it. The next version takes it out here and in
             gate-writer/files/evaluate.jq.
  written    the minimum level of the one client (spec.attributes["minimum.acr.value"]), "off" when empty or absent, "invalid" when it
             is not a level written as the contract allows (letters, digits, : . _ -, 1 to 63); "" unless found is "yes".
  confirmed  the same value, only when the provider has confirmed it: status.observedGeneration exists and is at least
             metadata.generation, and Ready is True. Otherwise "not confirmed". "" unless found is "yes".
*/}}
{{- define "selfservice-krateo.consoleState" -}}
{{- $sso := include "selfservice-krateo.openstackSso" . | include "selfservice-krateo.parsed" | fromYaml -}}
{{- if $sso -}}
{{-   $labelled := list -}}
{{-   if .Capabilities.APIVersions.Has "keycloak.ogen.krateo.io/v1/KeycloakClient" -}}
{{-     range $c := (lookup "keycloak.ogen.krateo.io/v1" "KeycloakClient" .Release.Namespace "").items | default list -}}
{{-       if has (dig "metadata" "labels" "krateo.io/console-client" "" $c | toString) (list "keystone" "horizon") -}}
{{-         $labelled = append $labelled $c -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{-   $found := "none" -}}
{{-   $written := "" -}}
{{-   $confirmed := "" -}}
{{-   if gt (len $labelled) 1 -}}
{{-     $found = "many" -}}
{{-   else if eq (len $labelled) 1 -}}
{{-     $c := index $labelled 0 -}}
{{-     if ne (dig "spec" "clientId" "" $c | toString) $sso.clientId -}}
{{-       $found = "mismatch" -}}
{{-     else -}}
{{-       $found = "yes" -}}
{{-       $lv := dig "spec" "attributes" "minimum.acr.value" "" $c | toString -}}
{{-       if eq $lv "" -}}{{- $lv = "off" -}}{{- end -}}
{{-       if not (regexMatch "^[A-Za-z0-9:._-]{1,63}$" $lv) -}}{{- $lv = "invalid" -}}{{- end -}}
{{-       $written = $lv -}}
{{-       $confirmed = "not confirmed" -}}
{{-       $st := dig "status" dict $c -}}
{{-       if hasKey $st "observedGeneration" -}}
{{-         if ge (int64 (index $st "observedGeneration")) (int64 (dig "metadata" "generation" 0 $c)) -}}
{{-           range $cond := (dig "status" "conditions" list $c) -}}
{{-             if and (eq (dig "type" "" $cond | toString) "Ready") (eq (dig "status" "" $cond | toString) "True") -}}
{{-               $confirmed = $lv -}}
{{-             end -}}
{{-           end -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{-   dict "clientId" $sso.clientId "found" $found "written" $written "confirmed" $confirmed | toJson -}}
{{- end -}}
{{- end -}}

{{/*
The namespace the console report is written to: the platform key console-reports-namespace, else the broker namespace. The namespace must exist before the key is
set (the gate-writer chart can create it, consoleReports.create): this chart does not create it, and the render stops with a
sentence when the namespace is KNOWN to be missing: lookups answer (the namespace of this release can be read) and the named one is not there. Where they
do not answer (a render without a cluster) nothing is known and nothing stops.
*/}}
{{- define "selfservice-krateo.consoleReportsNamespace" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" (include "selfservice-krateo.brokerNamespace" .) "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $ns := include "selfservice-krateo.platformKey" (list . $p "console-reports-namespace") | trim -}}
{{- if and $ns (or (gt (len $ns) 63) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $ns)) (hasPrefix "tenant-" $ns)) -}}
{{-   fail "krateo-system/selfservice-platform console-reports-namespace must be the name of a namespace of the platform (a-z, 0-9, -, at most 63 characters), not a customer's" -}}
{{- end -}}
{{- if and $ns (lookup "v1" "Namespace" "" .Release.Namespace) (not (lookup "v1" "Namespace" "" $ns)) -}}
{{-   fail "krateo-system/selfservice-platform console-reports-namespace names a namespace that does not exist; create it with gate-writer consoleReports.create first" -}}
{{- end -}}
{{- $ns | default (include "selfservice-krateo.brokerNamespace" .) -}}
{{- end -}}
