{{/*
Service desk verification Job, applied INSIDE the child (vcluster init manifests) only while
childKrateo.serviceDesk.verifyRequest.id is set (docs/service-desk.md). It checks the conversation and reply kinds of
zendesk-kog against ONE existing request, through the child's Kubernetes API: it creates and reads
ZendeskRequestConversation and ZendeskRequestReply objects, whose Configurations (rendered by zendesk-organisations)
name the SAME token Secret the service desk already uses. The Job mounts no Secret, reads none and creates none: the
end-user token is read by the kinds' controllers, never by the Job. It prints PASS or FAIL lines only and exits 1 on
any FAIL. It sends no more than one comment to Zendesk, however many times it runs: the reply's reference is fixed
for the request id.

With history on, it also reads the request's ZendeskRequestHistory (read-only: nothing is sent to Zendesk) and checks that
its status and created time are present. With history off nothing of it renders.

Args: (list <childNs> <orgNs> <orgName> <requestId> <image> <history bool>)
*/}}
{{- define "selfservice-krateo.serviceDeskVerify" -}}
{{- $childNs := index . 0 -}}
{{- $orgNs := index . 1 -}}
{{- $orgName := index . 2 -}}
{{- $id := index . 3 -}}
{{- $image := index . 4 -}}
{{- $hist := index . 5 -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: zendesk-verify
  namespace: {{ $childNs | quote }}
---
{{/* A ClusterRole, not a Role: the organisation's namespace is created by zendesk-organisations after these init
     manifests apply, and a Role cannot be applied into a namespace that does not exist yet. The rules are the
     verbs the check needs on the two kinds and read on the request and the Configurations, nothing on Secrets.
     The subject is this Job's ServiceAccount only, never a tenant group. */}}
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: {{ printf "zendesk-verify-%s" $childNs | quote }}
rules:
  - apiGroups: ["zendesk.ogen.krateo.io"]
    resources: ["zendeskrequests", "zendeskrequestconversationconfigurations", "zendeskrequestreplyconfigurations"{{ if $hist }}, "zendeskrequesthistoryconfigurations"{{ end }}]
    verbs: ["get", "list"]
{{- if $hist }}
  - apiGroups: ["zendesk.ogen.krateo.io"]
    resources: ["zendeskrequesthistories"]
    verbs: ["get", "list", "create", "delete"]
{{- end }}
  - apiGroups: ["zendesk.ogen.krateo.io"]
    resources: ["zendeskrequestconversations", "zendeskrequestreplies"]
    verbs: ["get", "list", "create", "delete"]
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: {{ printf "zendesk-verify-%s" $childNs | quote }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: {{ printf "zendesk-verify-%s" $childNs | quote }}
subjects:
  - kind: ServiceAccount
    name: zendesk-verify
    namespace: {{ $childNs | quote }}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ printf "zendesk-verify-%s" $id | quote }}
  namespace: {{ $childNs | quote }}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 2400
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      serviceAccountName: zendesk-verify
      restartPolicy: Never
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: verify
          image: {{ $image | quote }}
          env:
            - { name: HOME, value: /tmp }
            - { name: NS, value: {{ $orgNs | quote }} }
            - { name: ORG, value: {{ $orgName | quote }} }
            - { name: REQUEST_ID, value: {{ $id | quote }} }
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
              G=zendesk.ogen.krateo.io/v1alpha1
              CONV=zendeskrequestconversations.zendesk.ogen.krateo.io
              REPLY=zendeskrequestreplies.zendesk.ogen.krateo.io
              fails=0
              pass() { echo "PASS $*"; }
              fail() { echo "FAIL $*"; fails=$((fails+1)); }
              finish() {
                kubectl -n "$NS" delete "$CONV/zd-verify-$REQUEST_ID" --ignore-not-found >/dev/null 2>&1
                if [ "$fails" -gt 0 ]; then echo "FAIL summary: $fails check(s) failed for request $REQUEST_ID"; exit 1; fi
                echo "PASS summary: all checks passed for request $REQUEST_ID"; exit 0
              }
              # wait COND-DESCRIPTION SECONDS cmd... : poll a command until it succeeds.
              wait_for() { local d="$1" n="$2"; shift 2; local i=0; while [ "$i" -lt "$n" ]; do "$@" >/dev/null 2>&1 && return 0; sleep 5; i=$((i+5)); done; return 1; }

              # The kinds exist only once the child's provider has generated them.
              crds_ready() { kubectl get crd "$CONV" "$REPLY" >/dev/null 2>&1; }
              wait_for crds 900 crds_ready && pass "kinds present: conversation and reply" || { fail "kinds missing: zendesk-kog >= 0.4.0 with conversation and reply enabled is not installed in this child"; finish; }
              cfgs_ready() { kubectl -n "$NS" get zendeskrequestconversationconfigurations.zendesk.ogen.krateo.io/"$ORG" zendeskrequestreplyconfigurations.zendesk.ogen.krateo.io/"$ORG" >/dev/null 2>&1; }
              wait_for cfgs 600 cfgs_ready && pass "configurations present for organisation $ORG" || { fail "configurations missing for organisation $ORG"; finish; }

              # The reference this request was filed with, from the matching ZendeskRequest.
              REF=$(kubectl -n "$NS" get zendeskrequests.zendesk.ogen.krateo.io -o json 2>/dev/null \
                | jq -r --arg id "$REQUEST_ID" '[.items[] | select((.status.id|tostring) == $id)][0].spec.krateo_reference // ""')

              conv_apply() {
                kubectl -n "$NS" delete "$CONV/zd-verify-$REQUEST_ID" --ignore-not-found >/dev/null 2>&1
                kubectl apply -f - >/dev/null 2>&1 <<YAML
              apiVersion: $G
              kind: ZendeskRequestConversation
              metadata: {name: zd-verify-$REQUEST_ID, namespace: $NS}
              spec:
                configurationRef: {name: $ORG, namespace: $NS}
                request_id: $REQUEST_ID
              YAML
              }
              conv_ready() { [ "$(kubectl -n "$NS" get "$CONV/zd-verify-$REQUEST_ID" -o json 2>/dev/null | jq -r '(.status.comments // null) != null')" = true ]; }
              conv_json() { kubectl -n "$NS" get "$CONV/zd-verify-$REQUEST_ID" -o json 2>/dev/null; }
              read_conversation() { conv_apply && wait_for conversation 300 conv_ready && conv_json; }

              J=$(read_conversation)
              if [ -z "$J" ]; then fail "conversation of request $REQUEST_ID could not be read"; finish; fi
              N=$(echo "$J" | jq '.status.comments | length')
              [ "$N" -ge 1 ] && pass "conversation read: $N comment(s), truncated=$(echo "$J" | jq -r '.status.truncated // false')" || { fail "conversation holds no comment"; finish; }
              # Order: oldest first, created_at never decreasing, ids unique.
              echo "$J" | jq -e '[.status.comments[].created_at] as $c | ($c == ($c | sort)) and ([.status.comments[].id] | (unique | length) == length)' >/dev/null \
                && pass "order: oldest first, no repeated comment" || fail "order: comments are not oldest first, or one repeats"
              echo "$J" | jq -e '(.status.comment_count // 0) >= (.status.comments | length)' >/dev/null \
                && pass "paging: comment_count covers the comments returned" || fail "paging: comment_count is below the comments returned"
              # Our reference line in the first comment.
              if [ -z "$REF" ]; then fail "reference: no ZendeskRequest with status.id $REQUEST_ID in $NS to take the reference from"
              elif echo "$J" | jq -e --arg ref "$REF" '.status.comments[0].body | split("\n") | any(. == ("[krateo-ref: " + $ref + "]"))' >/dev/null; then pass "reference line present in the first comment"
              else fail "reference line [krateo-ref: <reference>] absent from the first comment"; fi

              # Reply: one fixed reference per request id, so a re-run of this Job cannot add a second comment.
              RREF="verify-$REQUEST_ID"
              TEXT="krateo service desk verification $RREF"
              reply_apply() {
                kubectl -n "$NS" delete "$REPLY/zd-verify-$REQUEST_ID" --ignore-not-found >/dev/null 2>&1
                kubectl apply -f - >/dev/null 2>&1 <<YAML
              apiVersion: $G
              kind: ZendeskRequestReply
              metadata: {name: zd-verify-$REQUEST_ID, namespace: $NS}
              spec:
                configurationRef: {name: $ORG, namespace: $NS}
                request_id: $REQUEST_ID
                body: "$TEXT"
                reference: $RREF
              YAML
              }
              reply_ready() { [ "$(kubectl -n "$NS" get "$REPLY/zd-verify-$REQUEST_ID" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length > 0')" = true ]; }
              count_sent() { echo "$1" | jq --arg t "$TEXT" '[.status.comments[] | select(.body | contains($t))] | length'; }
              before=$(count_sent "$J")
              reply_apply && wait_for reply 300 reply_ready && pass "reply sent and Ready" || { fail "reply did not become Ready"; finish; }
              J=$(read_conversation)
              c1=$(count_sent "$J")
              [ "$c1" = 1 ] && pass "reply read back: present once in the conversation" || fail "reply read back: found $c1 time(s), want 1 (before: $before)"
              # Retry: the same CR deleted and created again with the same reference must not send again.
              reply_apply && wait_for reply 300 reply_ready || fail "reply retry did not become Ready"
              J=$(read_conversation)
              c2=$(count_sent "$J")
              [ "$c2" = 1 ] && pass "retry: no duplicate send (still once)" || fail "retry: found $c2 time(s), want 1"
              kubectl -n "$NS" delete "$REPLY/zd-verify-$REQUEST_ID" --ignore-not-found >/dev/null 2>&1
{{- if $hist }}
              # History: read-only, one object per request; status and created time must be present.
              HIST=zendeskrequesthistories.zendesk.ogen.krateo.io
              kubectl -n "$NS" delete "$HIST/zd-verify-$REQUEST_ID" --ignore-not-found >/dev/null 2>&1
              kubectl apply -f - >/dev/null 2>&1 <<YAML
              apiVersion: $G
              kind: ZendeskRequestHistory
              metadata: {name: zd-verify-$REQUEST_ID, namespace: $NS}
              spec:
                configurationRef: {name: $ORG, namespace: $NS}
                request_id: $REQUEST_ID
              YAML
              hist_ready() { [ "$(kubectl -n "$NS" get "$HIST/zd-verify-$REQUEST_ID" -o json 2>/dev/null | jq -r '(.status.status // "") != ""')" = true ]; }
              if wait_for history 300 hist_ready; then
                kubectl -n "$NS" get "$HIST/zd-verify-$REQUEST_ID" -o json | jq -e '(.status.status // "") != "" and (.status.created_at // "") != ""' >/dev/null \
                  && pass "history read: status and created time present" || fail "history: status or created time absent"
              else fail "history of request $REQUEST_ID could not be read"; fi
              kubectl -n "$NS" delete "$HIST/zd-verify-$REQUEST_ID" --ignore-not-found >/dev/null 2>&1
{{- end }}
              finish
      volumes:
        - { name: tmp, emptyDir: {} }
{{- end -}}
