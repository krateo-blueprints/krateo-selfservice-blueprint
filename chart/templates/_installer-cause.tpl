{{/*
installer-cause (docs/child-cause.md): the one small Deployment the child runs so that the tenant, and the platform, can see WHY the
child's platform has not come up. Applied INSIDE the child (vcluster init manifests), always.

A child's platform is installed by its own core-provider from the CompositionDefinition krateo-system/installer. When that cannot read its chart
(a name that does not resolve, a registry that refuses), the reason stands in exactly one place, in that CompositionDefinition's Ready
condition, inside the child, and nothing on the parent can read it (the parent holds no credential for the child). So the child says it:
this pod reads the Ready condition of the CompositionDefinition installer and, once that is Ready, of the child's Installer composition, and
writes reason and message into the ConfigMap installer-cause. The ConfigMap carries vcluster's force-sync annotation, so the syncer (which
runs in the tenant's host namespace, out of the tenant's reach) copies it there, where the selfservice-status RESTAction (stage childCause)
reads it and projects it into the composition's status.health message. Same mechanism as the child access token (docs/child-access.md).

What it does, every 30 seconds:
  - reads the two conditions (read only: get/list on two kinds, one namespace);
  - writes the ConfigMap ONLY when state, source, reason or message changed, and otherwise at most every 2 minutes (a heartbeat that
    refreshes observedAt, so the host can tell a stuck reporter from a stable cause: after 5 minutes the host shows the cause as last known).
It writes nothing else, creates nothing, holds no Secret and no token of anything but its own ServiceAccount, and decides nothing: the text is only ever
shown. The host treats it as untrusted (the child's administrator can write the ConfigMap too) and masks and caps it before it reaches a status.

It is a platform part: namespace krateo-system, the platform's tier label, requests 5m CPU / 24Mi (the whole of what it takes from the tenant's
quota), read-only root file system, not root, no capability. If it cannot run (quota, image), nothing gets worse: the host then reports "no pod yet"
as before, plus when the child was created.

Args: (list <childNs> <image>)
*/}}
{{- define "selfservice-krateo.installerCause" -}}
{{- $ns := index . 0 -}}
{{- $image := index . 1 -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: installer-cause
  namespace: {{ $ns | quote }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: installer-cause
  namespace: {{ $ns | quote }}
rules:
  - apiGroups: ["core.krateo.io"]
    resources: ["compositiondefinitions"]
    verbs: ["get", "list"]
  - apiGroups: ["composition.krateo.io"]
    resources: ["installers"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["installer-cause"]
    verbs: ["get", "patch", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: installer-cause
  namespace: {{ $ns | quote }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: installer-cause
subjects:
  - kind: ServiceAccount
    name: installer-cause
    namespace: {{ $ns | quote }}
---
{{- /* No data here on purpose: applying the manifest again (a config change) must not reset what the reporter wrote. */}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: installer-cause
  namespace: {{ $ns | quote }}
  labels:
    app.kubernetes.io/name: installer-cause
    krateo.io/tier: platform
  annotations:
    vcluster.loft.sh/force-sync: "true"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: installer-cause
  namespace: {{ $ns | quote }}
  labels:
    app.kubernetes.io/name: installer-cause
    krateo.io/tier: platform
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: installer-cause
  template:
    metadata:
      labels:
        app.kubernetes.io/name: installer-cause
        krateo.io/tier: platform
    spec:
      serviceAccountName: installer-cause
      automountServiceAccountToken: true
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: reporter
          image: {{ $image | quote }}
          env:
            - { name: HOME, value: /tmp }
            - { name: NS, value: {{ $ns | quote }} }
          resources:
            requests: { cpu: 5m, memory: 24Mi }
            limits: { cpu: 100m, memory: 64Mi }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: tmp, mountPath: /tmp }
          command:
            - /bin/bash
            - -c
            - |
              set -uo pipefail
              last=""; lastw=0
              # The Ready condition of one object as {state, reason, message}; state is notReady when the condition is not True.
              cond='([.status.conditions[]? | select(.type == "Ready")] | .[0]) as $c
                    | if $c == null then {state: "notReady", reason: "NoReadyCondition", message: "no Ready condition yet"}
                      elif $c.status == "True" then {state: "ok", reason: "", message: ""}
                      else {state: "notReady", reason: ($c.reason // "NotReady"), message: ($c.message // "")} end'
              while true; do
                out=""
                if cd=$(kubectl -n "$NS" get compositiondefinitions.core.krateo.io installer -o json 2>/tmp/err); then
                  r=$(printf '%s' "$cd" | jq -c "$cond")
                  if [ "$(printf '%s' "$r" | jq -r .state)" = ok ]; then
                    if inst=$(kubectl -n "$NS" get installers.composition.krateo.io -o json 2>/tmp/err); then
                      first=$(printf '%s' "$inst" | jq -c '.items | sort_by(.metadata.name) | .[0] // null')
                      if [ "$first" = null ]; then out=$(jq -nc '{state: "unknown", source: "Installer", reason: "NotCreated", message: "the child installer composition does not exist yet"}')
                      else out=$(printf '%s' "$first" | jq -c --arg n "$(printf '%s' "$first" | jq -r .metadata.name)" "($cond) + {source: (\"Installer/\" + \$n)}"); fi
                    elif grep -qiE 'NotFound|the server doesn.t have a resource type' /tmp/err; then
                      out=$(jq -nc '{state: "unknown", source: "Installer", reason: "NotCreated", message: "the child installer composition does not exist yet"}')
                    fi
                  else
                    out=$(printf '%s' "$r" | jq -c '. + {source: "CompositionDefinition/installer"}')
                  fi
                elif grep -qiE 'NotFound|the server doesn.t have a resource type' /tmp/err; then
                  out=$(jq -nc '{state: "unknown", source: "CompositionDefinition/installer", reason: "NotCreated", message: "the child installer CompositionDefinition does not exist yet"}')
                fi
                # An API error (anything else) leaves the ConfigMap as it is: no news is not a change.
                if [ -n "$out" ]; then
                  # The cause is shown to the customer: it keeps the field and the reason, never the rejected value (hack/cause-redact.jq, one text in three charts).
                  out=$(printf '%s' "$out" | jq -c '
                  # redact: begin
                  def redact:
                    ((. // "") | tostring | gsub("[\\x00-\\x1f\\x7f]+"; " ") | gsub("://[^/\\s@]+@"; "://***@")) as $t
                    | ([$t | match("(invalid|unsupported|duplicate) value:|cannot unmarshal|\\bpatch:|unable to decode|conflict[^{]*\\{"; "i")] | .[0]) as $m
                    | (if $m == null then $t
                       else (($t[:$m.offset] | sub("[\\s:,;-]+$"; "")) + " (rejected value not shown)") end)
                    | sub("^ "; "")
                    | sub("\\{.*$"; " (rejected value not shown)") | gsub("[A-Za-z0-9+/=]{41,}"; "(rejected value not shown)");
                  # redact: end
                  (.message, .reason, .source) |= redact
                  | .message |= .[:1500] | .reason |= .[:200] | .source |= .[:200]
                  # cause-program: end
                  ')
                  key=$(printf '%s' "$out" | cksum)
                  now=$(date +%s)
                  if [ "$key" != "$last" ] || [ $((now - lastw)) -ge 120 ]; then
                    patch=$(printf '%s' "$out" | jq -c --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{data: {state: .state, source: (.source // ""), reason: (.reason // ""), message: (.message // ""), observedAt: $t}}')
                    if kubectl -n "$NS" patch configmap installer-cause --type merge -p "$patch" >/dev/null 2>&1; then last="$key"; lastw=$now; fi
                  fi
                fi
                sleep 30
              done
      volumes:
        - name: tmp
          emptyDir: { sizeLimit: 8Mi }
{{- end -}}
