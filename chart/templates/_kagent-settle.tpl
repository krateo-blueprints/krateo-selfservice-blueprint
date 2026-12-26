{{/*
kagent-settle: a workaround for kagent-dev/kagent#2599, applied INSIDE the child (vcluster init
manifests) when the Autopilot fleet is enabled.

kagent never retries an Agent that referenced a not-yet-created Agent or MCP server: it stays
Accepted=False ("failed to compile agent …: Agent.kagent.dev "k8s-agent" not found") until its
spec changes or the controller restarts. The autopilot Agent and the agents it calls are created
in the same release, so a fresh child hits this every time (both children provisioned on the GKE
demo did) and Autopilot never comes up.

Every 3 minutes this checks the Agents. If one is stuck on a "<Kind>.kagent.dev "<name>" not
found" whose object now EXISTS, it restarts kagent-controller once, which recompiles every Agent.
A reference that is genuinely missing is left alone, so this never restart-loops. Remove once
kagent fixes #2599.

Args: (list <namespace> <image>)
*/}}
{{- define "selfservice-krateo.kagentSettle" -}}
{{- $ns := index . 0 -}}
{{- $image := index . 1 -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kagent-settle
  namespace: {{ $ns | quote }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: kagent-settle
  namespace: {{ $ns | quote }}
rules:
  - apiGroups: ["kagent.dev"]
    resources: ["agents", "remotemcpservers", "mcpservers", "modelconfigs"]
    verbs: ["get", "list"]
  - apiGroups: ["apps"]
    resources: ["deployments"]
    resourceNames: ["kagent-controller"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: kagent-settle
  namespace: {{ $ns | quote }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: kagent-settle
subjects:
  - kind: ServiceAccount
    name: kagent-settle
    namespace: {{ $ns | quote }}
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: kagent-settle
  namespace: {{ $ns | quote }}
spec:
  schedule: "*/3 * * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 120
      template:
        spec:
          serviceAccountName: kagent-settle
          restartPolicy: Never
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            seccompProfile: { type: RuntimeDefault }
          containers:
            - name: settle
              image: {{ $image | quote }}
              env:
                - { name: HOME, value: /tmp }
                - { name: NS, value: {{ $ns | quote }} }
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
                  # Stuck agents: Accepted=False on a missing reference, as "<Kind>.kagent.dev \"<name>\" not found".
                  stuck=$(kubectl get agents.kagent.dev -n "$NS" -o json | jq -r '
                    .items[] | . as $a
                    | (.status.conditions // [])[]
                    | select(.type == "Accepted" and .status == "False")
                    | .message // ""
                    | capture("(?<kind>[A-Za-z]+)\\.kagent\\.dev \"(?<name>[^\"]+)\" not found")?
                    | "\($a.metadata.name) \(.kind) \(.name)"')
                  [ -n "$stuck" ] || { echo "no agent stuck on a missing reference"; exit 0; }
                  while read -r agent kind name; do
                    res=$(echo "$kind" | tr '[:upper:]' '[:lower:]')s
                    if kubectl get "$res.kagent.dev" "$name" -n "$NS" >/dev/null 2>&1; then
                      echo "agent $agent is stuck on $kind/$name, which now exists: restarting kagent-controller (kagent-dev/kagent#2599)"
                      kubectl rollout restart deploy/kagent-controller -n "$NS"
                      exit 0
                    fi
                    echo "agent $agent references $kind/$name, which does not exist: left alone"
                  done <<< "$stuck"
          volumes:
            - { name: tmp, emptyDir: {} }
{{- end -}}
