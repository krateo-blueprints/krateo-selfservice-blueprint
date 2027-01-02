{{/*
A name of at most 63 characters: a longer one is cut to its first 52, a "-", and the first 10 hex
digits of the SHA-256 of the full name. This is the rule vcluster applies to the host name of an object
it syncs, and it is reused here to bound the names this chart derives. Takes the full name.
*/}}
{{- define "selfservice-krateo.hashedName" -}}
{{- if gt (len .) 63 -}}
{{- printf "%s-%s" (substr 0 52 .) (substr 0 10 (sha256sum .)) -}}
{{- else -}}
{{- . -}}
{{- end -}}
{{- end -}}

{{/*
The name vcluster gives, on the HOST, to an object it syncs from a child: <name>-x-<namespace>-x-<child>,
where <child> is the vcluster's name, hashed over 63 characters (selfservice-krateo.hashedName).
Takes (dict "name" "namespace" "cluster"). Verified against real host names:
  krateo-clickstack-clickhouse-clickhouse-0-0-0-x-krateo-system-x-<tenant-a>
    -> krateo-clickstack-clickhouse-clickhouse-0-0-0-x-krat-9ab9647bb6
  krateo-clickstack-clickhouse-clickhouse-0-0-0-x-krateo-system-x-<tenant-b>
    -> krateo-clickstack-clickhouse-clickhouse-0-0-0-x-krat-422ad28058
test/charts/host-name-test pins both (the hashes are the real outputs for the two tenant names used there), and the cut points either side of 63.
*/}}
{{- define "selfservice-krateo.hostName" -}}
{{- include "selfservice-krateo.hashedName" (printf "%s-x-%s-x-%s" .name .namespace .cluster) -}}
{{- end -}}

{{/*
Per-tenant log shipper (see docs/log-shipper.md): the parent side of the stock otel-collector DaemonSet
the platform runs in the shared namespace krateo-tenant-logs for each child. The shipper reads only this
tenant's pod logs and inserts them into the child's own ClickHouse.

The shipper itself is a composition, like the child's Vcluster: an OtelCollectorDaemonset
(composition.krateo.io/<logShipper.compositionVersion>) in krateo-tenant-logs, whose spec this chart
derives from the release. The tenant's resource carries none of it.

THE SWITCH is the platform's, never the resource's: the key tenant-log-shipper of the admin-owned
ConfigMap krateo-system/selfservice-platform ("true" turns it on for every child; absent or "false"
leaves every rendered object exactly as without the feature, tests/log_shipper_off_*_test.yaml).

Names. The composition is named <readable prefix>-<hash>: the first 28 characters of <owner>-<child>
(owner = the host namespace without tenant-, a trailing "-" trimmed), "-", and the first 10 hex digits of
the SHA-256 of "<owner>/<child>". The hash is always there and "/" cannot occur in either part, so two
different pairs never share a name (owner a-b with child c and owner a with child b-c do not), and the
whole is at most 39 characters: core-provider refuses a composition name over 44, and appends -<8
characters> to make the Helm release name, which the shipper chart limits to 48. The shipper chart
does not name anything from the release: this chart passes the composition's name as
tenantShipper.name, and the ServiceAccount, ConfigMap and DaemonSet are <name>-log-shipper, with
app.kubernetes.io/name=otel-collector-tenant-shipper and app.kubernetes.io/instance=<name> on the
pods. So the NetworkPolicy and the RoleBinding both name the shipper in the same render as the
composition. The reader, SecretStore,
ExternalSecret and target Secret are named from the composition's name and inherit its uniqueness.

Emits the resolved settings as YAML (fromYaml it), or nothing when the switch is off or absent.
Used by log-shipper.yaml and networkpolicy.yaml.
*/}}
{{- define "selfservice-krateo.logShipper" -}}
{{- include "selfservice-krateo.applyPlatform" . -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $switch := include "selfservice-krateo.platformKey" (list $ $p "tenant-log-shipper") | default "" | toString -}}
{{- if not (has $switch (list "" "true" "false")) -}}
{{-   fail "krateo-system/selfservice-platform tenant-log-shipper must be \"true\" or \"false\"" -}}
{{- end -}}
{{- if eq $switch "true" -}}
{{-   $shipperNs := "krateo-tenant-logs" -}}
{{-   $ns := .Release.Namespace -}}
{{-   if not (hasPrefix "tenant-" $ns) -}}
{{-     fail "log shipper: the host namespace must be tenant-<owner>, order this platform in a namespace of that shape" -}}
{{-   end -}}
{{-   $version := (.Values.logShipper).compositionVersion | default "" -}}
{{-   if not (regexMatch "^v[0-9]+-[0-9]+-[0-9]+$" $version) -}}
{{-     fail "log shipper: logShipper.compositionVersion must look like v0-1-43" -}}
{{-   end -}}
{{-   if not (lookup "v1" "Namespace" "" $shipperNs) -}}
{{-     fail (printf "log shipper: the platform turned it on (tenant-log-shipper) but the namespace %s does not exist: the platform installer creates it (PodSecurity privileged, quota, LimitRange)" $shipperNs) -}}
{{-   end -}}
{{-   $cluster := include "selfservice-krateo.clusterName" . -}}
{{-   $owner := trimPrefix "tenant-" $ns -}}
{{-   $comp := printf "%s-%s" (trimSuffix "-" (trunc 28 (printf "%s-%s" $owner $cluster))) (substr 0 10 (sha256sum (printf "%s/%s" $owner $cluster))) -}}
{{-   $alias := printf "%s-log-clickhouse" $cluster -}}
{{-   $hostSecret := include "selfservice-krateo.hostName" (dict "name" "chlog-writer" "namespace" "krateo-system" "cluster" $cluster) -}}
{{/* External Secrets' controller, read from the profile itself: no composition may name it. A profile written before the key existed lacks the default here. */}}
{{-   $eso := (include "selfservice-krateo.profileSpec" . | fromJson).externalSecretsController | default dict }}
controllerName: {{ $eso.name | default "external-secrets" | quote }}
controllerNamespace: {{ $eso.namespace | default "krateo-system" | quote }}
shipperNamespace: {{ $shipperNs | quote }}
tenantNamespace: {{ $ns | quote }}
cluster: {{ $cluster | quote }}
compositionVersion: {{ $version | quote }}
composition: {{ $comp | quote }}
serviceAccount: {{ printf "%s-log-shipper" $comp | quote }}
alias: {{ $alias | quote }}
endpoint: {{ printf "%s.%s.svc:9000" $alias $ns | quote }}
secretName: {{ printf "%s-chlog-writer" $comp | quote }}
hostSecret: {{ $hostSecret | quote }}
reader: {{ printf "%s-chlog-reader" $comp | quote }}
{{- end -}}
{{- end -}}
