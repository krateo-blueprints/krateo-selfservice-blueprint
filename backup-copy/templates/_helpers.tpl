{{- define "backup-copy.labels" -}}
app.kubernetes.io/name: backup-copy
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "backup-copy.image" -}}
{{- $i := .Values.image -}}
{{- $tag := default .Chart.Version $i.tag -}}
{{- if $i.digest -}}{{ printf "%s:%s@%s" $i.repository $tag $i.digest }}{{- else -}}{{ printf "%s:%s" $i.repository $tag }}{{- end -}}
{{- end -}}

{{- /* The port the NetworkPolicy opens to an endpoint: egress.port, else the port written in the endpoint, else 443 (https) or 80 (http). */ -}}
{{- define "backup-copy.port" -}}
{{- $e := . -}}
{{- $explicit := 0 -}}
{{- if $e.egress -}}{{- $explicit = (default 0 $e.egress.port) | int -}}{{- end -}}
{{- if gt $explicit 0 -}}{{ $explicit }}
{{- else -}}
{{- $p := regexFind ":[0-9]+$" $e.endpoint -}}
{{- if $p -}}{{ trimPrefix ":" $p }}{{- else if hasPrefix "https://" $e.endpoint -}}443{{- else -}}80{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
Parses one CIDR and says what is wrong with it, or renders nothing when it is acceptable. The value is PARSED, not compared with a
spelling: an address (four decimal octets 0-255 without a leading zero, or an IPv6 form of 1-4 hex digit groups with at most one "::" and
an optional dotted IPv4 tail, no zone) and a decimal prefix length no longer than the address allows. A prefix length of 0, whatever the
address and however it is written (0.0.0.0/0, 1.2.3.4/0, ::/0, 0::0/0, 0:0:0:0:0:0:0:0/00), matches every address and is refused.
*/ -}}
{{- define "backup-copy.cidrProblem" -}}
{{- $s := toString . -}}
{{- $parts := splitList "/" $s -}}
{{- if ne (len $parts) 2 -}}
is not a CIDR: it needs an address, a "/" and a prefix length
{{- else -}}
{{- $addr := index $parts 0 -}}
{{- $plen := index $parts 1 -}}
{{- $v4 := "^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$" -}}
{{- $max := 0 -}}
{{- $ok := false -}}
{{- if regexMatch $v4 $addr -}}
{{-   $ok = true -}}{{- $max = 32 -}}
{{- else if contains ":" $addr -}}
{{-   $max = 128 -}}
{{-   $halves := splitList "::" $addr -}}
{{-   if le (len $halves) 2 -}}
{{-     $groups := 0 -}}
{{-     $bad := false -}}
{{-     range $hi, $half := $halves -}}
{{-       if $half -}}
{{-         $gs := splitList ":" $half -}}
{{-         range $gi, $g := $gs -}}
{{-           if and (eq $hi (sub (len $halves) 1)) (eq $gi (sub (len $gs) 1)) (contains "." $g) -}}
{{-             if regexMatch $v4 $g -}}{{- $groups = add $groups 2 -}}{{- else -}}{{- $bad = true -}}{{- end -}}
{{-           else if regexMatch "^[0-9a-fA-F]{1,4}$" $g -}}{{- $groups = add1 $groups -}}
{{-           else -}}{{- $bad = true -}}
{{-           end -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-     if not $bad -}}
{{-       if and (eq (len $halves) 2) (le $groups 7) -}}{{- $ok = true -}}
{{-       else if and (eq (len $halves) 1) (eq $groups 8) -}}{{- $ok = true -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- if not $ok -}}
has an address that is not a valid IPv4 or IPv6 address
{{- else if not (regexMatch "^[0-9]{1,3}$" $plen) -}}
has a prefix length that is not a decimal number
{{- else if gt ($plen | int) $max -}}
has a prefix length above {{ $max }}
{{- else if eq ($plen | int) 0 -}}
has prefix length 0: it matches every address, so it opens the pod to every address
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
The addresses egress.publicInternet never reaches: the private IPv4 ranges (RFC 1918), the carrier-grade NAT range and link-local (which holds the cloud
metadata service), so a public store cannot be a way into the cluster network or the node. egress.exceptExtra adds to them. IPv4 only.
*/ -}}
{{- define "backup-copy.publicExcept" -}}
{{- $x := list "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" "169.254.0.0/16" -}}
{{- range ((default dict .egress).exceptExtra | default list) -}}{{- if not (has . $x) -}}{{- $x = append $x . -}}{{- end -}}{{- end -}}
{{- $x | toYaml -}}
{{- end -}}

{{- /*
The peers of one endpoint, as a YAML list of NetworkPolicyPeers (ip blocks first, then the raw peers). With egress.publicInternet (validate.yaml
refuses it together with cidrs or to) the one peer is 0.0.0.0/0 minus the private ranges: an object store on the public internet that publishes no
address ranges. IPv4 only: an IPv6 address of the store is not reachable through it.
*/ -}}
{{- define "backup-copy.peers" -}}
{{- $peers := list -}}
{{- if .egress -}}
{{- if .egress.publicInternet -}}
{{- $peers = append $peers (dict "ipBlock" (dict "cidr" "0.0.0.0/0" "except" (include "backup-copy.publicExcept" . | fromYamlArray))) -}}
{{- end -}}
{{- range .egress.cidrs | default list }}{{ $peers = append $peers (dict "ipBlock" (dict "cidr" .)) }}{{ end -}}
{{- range .egress.to | default list }}{{ $peers = append $peers . }}{{ end -}}
{{- end -}}
{{- $peers | toYaml -}}
{{- end -}}

{{- /*
The ExternalSecret an endpoint asks for, as JSON, or "" when it asks for none: the target Secret's name, the two keys it is given, the store, the two
remote keys, their optional properties and the refresh interval, every default filled in. Two endpoints that name the same Secret must produce the same JSON.
*/ -}}
{{- define "backup-copy.externalSecret" -}}
{{- $e := . -}}
{{- $x := default dict $e.externalSecret -}}
{{- if $x.enabled -}}
{{- $ref := $e.credentialsSecretRef -}}
{{- $store := default dict $x.storeRef -}}
{{- dict "name" $ref.name "accessKeyIdKey" (default "ACCESS_KEY_ID" $ref.accessKeyIdKey) "secretAccessKeyKey" (default "ACCESS_SECRET_KEY" $ref.secretAccessKeyKey) "storeKind" (default "ClusterSecretStore" $store.kind) "storeName" ($store.name | default "") "accessKeyIdRemoteKey" ($x.accessKeyIdRemoteKey | default "") "secretAccessKeyRemoteKey" ($x.secretAccessKeyRemoteKey | default "") "accessKeyIdRemoteProperty" ($x.accessKeyIdRemoteProperty | default "") "secretAccessKeyRemoteProperty" ($x.secretAccessKeyRemoteProperty | default "") "refreshInterval" (default "1h" $x.refreshInterval) | toJson -}}
{{- end -}}
{{- end -}}

{{- /* The host of a URL, without any user or password (user:password@host), for messages. A copy per chart, deliberately not shared. */ -}}
{{- define "backup-copy.hostOf" -}}
{{- last (splitList "@" (first (splitList "/" (last (splitList "://" .))))) -}}
{{- end -}}
{{- define "backup-copy.hasUserinfo" -}}
{{- if contains "@" (first (splitList "/" (last (splitList "://" .)))) -}}yes{{- end -}}
{{- end -}}
