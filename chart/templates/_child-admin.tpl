{{/*
The child admin's password (docs/child-admin-password.md). It is never a value of this chart and never in a CR spec, a values file or a
ConfigMap: it lives in ONE host Secret, <cluster>-admin-password, in the tenant's host namespace, and vcluster syncs that Secret into the
child as krateo-system/admin-password (sync.fromHost.secrets.mappings.byName), where the child portal's built-in `admin` reuses it.

Returns JSON {mode, name, dataB64}, only meaningful with parent SSO off (with it on, the child generates its own break-glass password and
nothing is rendered here):
  mode "generate"  nothing exists to keep: External Secrets generates it once (the Password generator, refreshInterval 0), as for the next
                   LLM key. dataB64 is empty.
  mode "adopt"     a password already exists and MUST be kept, or the current admin is locked out: the Secret is rendered by this release
                   with the existing value (base64), and labelled krateo.io/admin-password-source=adopted so every later render keeps
                   rendering it. Sources, first match wins:
                     1. the host Secret itself, when it carries the adopted label (keeps the value);
                     2. the deprecated childAdmin.password of the CR (its value is read here and never written anywhere else);
                     3. the live Vcluster CR's init manifests, where releases before this one seeded the child's admin-password Secret:
                        the value of a tenant whose CR no longer carries childAdmin.password.
  A host Secret that exists and is NOT labelled adopted was made by External Secrets: mode generate again (the same objects, no change).

Fail closed (a wrong "nothing exists" would generate a NEW password and the sync would replace the one the admin signs in with):
  - an upgrade whose own namespace cannot be read: the lookups are not answering;
  - the live init manifests mention admin-password, but no password could be read from them.
All three lookups are COLLECTION reads filtered by name here (chart-inspector grants a named lookup write verbs; see vcluster.yaml).
*/}}
{{- define "selfservice-krateo.childAdminPassword" -}}
{{- $ns := .Release.Namespace -}}
{{- $cluster := include "selfservice-krateo.clusterName" . -}}
{{- $name := printf "%s-admin-password" $cluster -}}
{{- $found := dict -}}
{{- range $s := (lookup "v1" "Secret" $ns "").items | default list -}}
{{-   if eq $s.metadata.name $name -}}{{- $_ := set $found "s" $s -}}{{- end -}}
{{- end -}}
{{- $mode := "generate" -}}
{{- $b64 := "" -}}
{{- if $found.s -}}
{{-   if eq (dig "metadata" "labels" "krateo.io/admin-password-source" "" $found.s) "adopted" -}}
{{-     $b64 = dig "data" "password" "" $found.s -}}
{{-     if not $b64 -}}{{- fail (printf "the adopted child admin Secret %s/%s has no key password: refusing to render it empty, which would replace the password the child admin signs in with" $ns $name) -}}{{- end -}}
{{-     $mode = "adopt" -}}
{{-   end -}}
{{- else -}}
{{-   $legacy := (.Values.childAdmin | default dict).password | default "" -}}
{{-   if not $legacy -}}
{{/*  Only where the Vcluster kind is served: a lookup of a kind the cluster does not serve is a render error, and a render with no such CRD
      (a CI render) must go on. Discovery (Capabilities) answers first, the same guard the child access lookup uses. Where it says no, the CRD list
      is read before giving up (a collection read: chart-inspector grants it get/list/watch only), so a client whose Capabilities lack a served
      kind cannot silently skip the one lookup that keeps a password from being replaced. */}}
{{-     $served := .Capabilities.APIVersions.Has "composition.krateo.io/v0-37-9/Vcluster" -}}
{{-     if not $served -}}
{{-       range $crd := (lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "").items | default list -}}
{{-         if eq $crd.metadata.name "vclusters.composition.krateo.io" -}}{{- $served = true -}}{{- end -}}
{{-       end -}}
{{-     end -}}
{{-     $vcs := list -}}
{{-     if $served -}}{{- $vcs = (lookup "composition.krateo.io/v0-37-9" "Vcluster" $ns "").items | default list -}}{{- end -}}
{{-     range $v := $vcs -}}
{{-       if eq $v.metadata.name $cluster -}}
{{-         $m := dig "spec" "experimental" "deploy" "vcluster" "manifests" "" $v -}}
{{-         if contains "name: admin-password" $m -}}
{{-           $blk := regexFind `(?s)name: admin-password\n.*?\n  password: "(?:[^"\\]|\\.)*"` $m -}}
{{-           $q := regexFind `"(?:[^"\\]|\\.)*"$` $blk -}}
{{-           if not $q -}}{{- fail (printf "the Vcluster %s/%s seeds an admin-password Secret in its init manifests, but no password could be read from it, so it cannot be carried to the generated Secret %s. Refusing to generate a new one: it would replace the password the child admin signs in with." $ns $cluster $name) -}}{{- end -}}
{{-           $legacy = (printf "{\"v\": %s}" $q | fromJson).v -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{-   if $legacy -}}
{{-     $b64 = b64enc $legacy -}}
{{-     $mode = "adopt" -}}
{{-   else if and .Release.IsUpgrade (not (lookup "v1" "Namespace" "" $ns)) -}}
{{-     fail (printf "refusing to generate a child admin password: this is an upgrade and the namespace %s cannot be read, so lookups are not answering and a missing Secret %s proves nothing. A new password would replace the one the child admin signs in with. The next resync renders again." $ns $name) -}}
{{-   end -}}
{{- end -}}
{{- dict "mode" $mode "name" $name "dataB64" $b64 | toJson -}}
{{- end -}}
