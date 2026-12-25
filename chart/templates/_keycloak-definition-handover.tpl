{{/*
The Job that hands the Keycloak application of a child from child-sso-federation's definitions to the platform installer's
(docs/child-keycloak-definition-handover.md). Seeded as an init manifest only when childKrateo.keycloak.definitionHandover.enabled is true
(default false). Arguments: (list $root $childNs $image $cfg) with $cfg: cluster, federationRelease, installerRelease, expected (a dict:
the SAME componentValues.keycloak node the render writes for the installer, $kcNode).
Namespaced rights only: reads and patches of the two applications and the definitions, reads of the Cluster and the volume claims.
*/}}
{{- define "selfservice-krateo.keycloakDefinitionHandover" -}}
{{- $root := index . 0 -}}
{{- $ns := index . 1 -}}
{{- $image := index . 2 -}}
{{- $cfg := index . 3 -}}
{{- $script := $root.Files.Get "files/keycloak-definition-handover.sh" -}}
{{- $expected := $cfg.expected | toJson -}}
{{- $suffix := printf "%s%s%s%s%s%s" $script $expected $cfg.cluster $cfg.federationRelease $cfg.installerRelease $cfg.markerFloor | sha256sum | trunc 8 -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: keycloak-definition-handover
  namespace: {{ $ns }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: keycloak-definition-handover
  namespace: {{ $ns }}
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["child-sso-federation-keycloak-source", "keycloak-handover", "keycloak-definition-handover"]
    verbs: ["get"]
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["get", "list"]
  - apiGroups: ["core.krateo.io"]
    resources: ["compositiondefinitions"]
    verbs: ["get", "list", "patch"]
  - apiGroups: ["composition.krateo.io"]
    resources: ["keycloaks", "keycloakconfigkogs"]
    verbs: ["get", "list", "patch"]
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["get", "list"]
  - apiGroups: ["postgresql.cnpg.io"]
    resources: ["clusters"]
    verbs: ["get"]
---
# A CustomResourceDefinition is cluster-scoped: a namespaced Role cannot grant its read. The one read the script makes is the Keycloak kind's
# CRD, by name.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: keycloak-definition-handover
rules:
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    resourceNames: ["keycloaks.composition.krateo.io"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: keycloak-definition-handover
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: keycloak-definition-handover
subjects:
  - kind: ServiceAccount
    name: keycloak-definition-handover
    namespace: {{ $ns }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: keycloak-definition-handover
  namespace: {{ $ns }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: keycloak-definition-handover
subjects:
  - kind: ServiceAccount
    name: keycloak-definition-handover
    namespace: {{ $ns }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: keycloak-definition-handover-script-{{ $suffix }}
  namespace: {{ $ns }}
data:
  run.sh: |-
{{ $script | indent 4 }}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: keycloak-definition-handover-{{ $suffix }}
  namespace: {{ $ns }}
  labels:
    app.kubernetes.io/name: keycloak-definition-handover
spec:
  backoffLimit: 6
  template:
    metadata:
      labels:
        app.kubernetes.io/name: keycloak-definition-handover
    spec:
      serviceAccountName: keycloak-definition-handover
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: handover
          image: {{ $image | quote }}
          command: ["/bin/bash", "/script/run.sh"]
          env:
            - { name: HOME, value: /tmp }
            - { name: NS, value: {{ $ns | quote }} }
            - { name: CLUSTER, value: {{ $cfg.cluster | quote }} }
            - { name: INSTALLER_RELEASE, value: {{ $cfg.installerRelease | quote }} }
            - { name: FED_RELEASE, value: {{ $cfg.federationRelease | quote }} }
            - { name: MARKER_FLOOR, value: {{ $cfg.markerFloor | quote }} }
            - name: EXPECTED
              value: {{ $expected | quote }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: script, mountPath: /script, readOnly: true }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - name: script
          configMap:
            name: keycloak-definition-handover-script-{{ $suffix }}
        - name: tmp
          emptyDir: {}
{{- end -}}
