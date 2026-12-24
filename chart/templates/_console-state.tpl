{{/*
The state of the OpenStack console's client, as four short strings and nothing else, for the one report that checks it
(selfservice-status reads it into status.console). Emits JSON, or nothing when this tenant has no OpenStack sign-in through the
platform's Keycloak. It reads the live KeycloakClient objects of the release namespace (a collection read, like the other lookups here)
and copies out ONLY these values; no other field of any client (a client's spec may hold a secret in clear) is ever put in the output.

  clientId   the client id this chart computed for the tenant (selfservice-krateo.openstackSso): the ONE place the name is made.
  found      "yes": exactly one client carries the label krateo.io/console-client=horizon in this namespace and its spec.clientId is clientId.
             "none": no client carries the label (also the first render, before the client exists, and a cluster without the kind).
             "many": more than one carries it. "mismatch": one carries it and its spec.clientId is another. The label only FINDS the
             client, it proves nothing: somebody with write access in the namespace could set it.
  written    the minimum level of the one client (spec.attributes["minimum.acr.value"]), "off" when empty or absent, "invalid" when it
             is not a level written as the contract allows (letters, digits, : . _ -, 1 to 63); "" unless found is "yes".
  confirmed  the same value, only when the provider has confirmed it: status.observedGeneration exists and is at least
             metadata.generation, and Ready is True. Otherwise "not confirmed". "" unless found is "yes".
*/}}
{{- define "selfservice-krateo.consoleState" -}}
{{- $sso := include "selfservice-krateo.openstackSso" . | fromYaml -}}
{{- if $sso -}}
{{-   $labelled := list -}}
{{-   if .Capabilities.APIVersions.Has "keycloak.ogen.krateo.io/v1/KeycloakClient" -}}
{{-     range $c := (lookup "keycloak.ogen.krateo.io/v1" "KeycloakClient" .Release.Namespace "").items | default list -}}
{{-       if eq (dig "metadata" "labels" "krateo.io/console-client" "" $c | toString) "horizon" -}}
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
