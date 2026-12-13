{{- /*
The read-only reader of a child's compositions (docs/composition-images.md, "The read-only reader"). Rendered into the
child's init manifests, only when childKrateo.blueprintRollout.enabled, as four documents:
  - ServiceAccount composition-reader in the child's namespace;
  - a long-lived token Secret for it (type kubernetes.io/service-account-token, filled by the child's controller);
  - ClusterRole krateo-composition-reader: get and list, nothing else, on the composition.krateo.io group (the
    compositions, whose status holds runningImages) and on core.krateo.io compositiondefinitions (to learn which kinds
    exist). A cluster-scoped role is unavoidable: the compositions live in namespaces the platform does not know, and the
    kinds are the blueprints the tenant is given. No Secrets, no wildcard verb, no write, no other group.
  - ClusterRoleBinding of that role to the account.
The grant is inside the child. It reads what the tenant, who is cluster-admin there, wrote or caused to be written, so a
reader of it treats the answer as the tenant's own claim.
Argument: the child's namespace.
*/}}
{{- define "selfservice-krateo.compositionReader" -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: composition-reader
  namespace: {{ . }}
---
apiVersion: v1
kind: Secret
type: kubernetes.io/service-account-token
metadata:
  name: composition-reader-token
  namespace: {{ . }}
  annotations:
    kubernetes.io/service-account.name: composition-reader
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: krateo-composition-reader
rules:
  - apiGroups: [composition.krateo.io]
    resources: ["*"]
    verbs: [get, list]
  - apiGroups: [core.krateo.io]
    resources: [compositiondefinitions]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: krateo-composition-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: krateo-composition-reader
subjects:
  - kind: ServiceAccount
    name: composition-reader
    namespace: {{ . }}
{{- end -}}
