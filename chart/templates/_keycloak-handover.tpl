{{/*
The one-shot Job that hands a child's live Keycloak stack from the profile's releases to the installer's `keycloak` feature
(docs/child-keycloak-one-source.md; the script is files/keycloak-handover.sh). Applied INSIDE the child through the vcluster init
manifests, which run before any init-helm entry.

Args: (list <root context> <child namespace> <image> <dict: cluster, dumpSize, mode>)

The Job name carries a hash of the script and its settings: a Job's pod template cannot change, so a changed script is a new Job,
and an unchanged one is left alone when vcluster applies the manifests again. The script ends at once once it has run (its marker
ConfigMap), so a re-applied Job costs nothing.
*/}}
{{- define "selfservice-krateo.keycloakHandover" -}}
{{- $root := index . 0 -}}
{{- $ns := index . 1 -}}
{{- $image := index . 2 -}}
{{- $cfg := index . 3 -}}
{{- $script := $root.Files.Get "files/keycloak-handover.sh" -}}
{{- $suffix := printf "%s%s%s%s" $script $cfg.mode $cfg.cluster ($cfg.targetImage | default "") | sha256sum | trunc 8 -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: keycloak-handover
  namespace: {{ $ns | quote }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: keycloak-handover
rules:
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    verbs: ["get", "list", "patch"]
  # helm uninstall of the two operator releases deletes what they rendered.
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterroles", "clusterrolebindings"]
    verbs: ["get", "list", "delete"]
  - apiGroups: ["admissionregistration.k8s.io"]
    resources: ["mutatingwebhookconfigurations", "validatingwebhookconfigurations"]
    verbs: ["get", "list", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: keycloak-handover
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: keycloak-handover
subjects:
  - kind: ServiceAccount
    name: keycloak-handover
    namespace: {{ $ns | quote }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: keycloak-handover
  namespace: {{ $ns | quote }}
rules:
  # helm keeps a release as Secrets of the namespace; the uninstall reads and deletes them.
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list", "delete"]
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "create", "delete"]
  - apiGroups: [""]
    resources: ["serviceaccounts", "services"]
    verbs: ["get", "delete"]
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "delete"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["roles", "rolebindings"]
    verbs: ["get", "delete"]
  # the dump and the Postgres image pin
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create"]
  - apiGroups: ["apps"]
    resources: ["statefulsets"]
    verbs: ["get"]
  - apiGroups: ["postgresql.cnpg.io"]
    resources: ["clusters"]
    verbs: ["get", "list", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: keycloak-handover
  namespace: {{ $ns | quote }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: keycloak-handover
subjects:
  - kind: ServiceAccount
    name: keycloak-handover
    namespace: {{ $ns | quote }}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: keycloak-handover-dump
  namespace: {{ $ns | quote }}
  annotations:
    helm.sh/resource-policy: keep
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: {{ $cfg.dumpSize | quote }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: keycloak-handover-script-{{ $suffix }}
  namespace: {{ $ns | quote }}
data:
  run.sh: |-
{{ $script | indent 4 }}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: keycloak-handover-{{ $cfg.mode }}-{{ $suffix }}
  namespace: {{ $ns | quote }}
spec:
  backoffLimit: 6
  template:
    spec:
      serviceAccountName: keycloak-handover
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        fsGroup: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: handover
          image: {{ $image | quote }}
          command: ["/bin/bash", "/script/run.sh"]
          env:
            - { name: HOME, value: /tmp }
            - { name: HELM_CACHE_HOME, value: /tmp/helm/cache }
            - { name: HELM_CONFIG_HOME, value: /tmp/helm/config }
            - { name: HELM_DATA_HOME, value: /tmp/helm/data }
            - { name: NS, value: {{ $ns | quote }} }
            - { name: CLUSTER, value: {{ $cfg.cluster | quote }} }
            - { name: OLD_CNPG, value: cnpg }
            - { name: NEW_CNPG, value: cloudnative-pg }
            - { name: OLD_KC_OPERATOR, value: keycloak-operator }
            - { name: NEW_KC_OPERATOR, value: keycloak-operator }
            - { name: STS, value: keycloak }
            - { name: DUMP_DIR, value: /dump }
            - { name: MODE, value: {{ $cfg.mode | quote }} }
{{- with $cfg.targetImage }}
            - { name: TARGET_IMAGE, value: {{ . | quote }} }
{{- end }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: script, mountPath: /script, readOnly: true }
            - { name: dump, mountPath: /dump }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - name: script
          configMap:
            name: keycloak-handover-script-{{ $suffix }}
        - name: dump
          persistentVolumeClaim:
            claimName: keycloak-handover-dump
        - name: tmp
          emptyDir: {}
{{- end -}}
