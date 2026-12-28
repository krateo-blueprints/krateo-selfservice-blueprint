{{/*
The node label of an Openstack order made inside a customer platform (ChildPlatformProfile childKrateo.openstack.controlPlaneNodeLabel).
The blueprint's own default, openstack-control-plane=enabled, has to be put on nodes by somebody; where nobody can label them, an order
that names no other label is refused. The platform writes its label into such an order:
  - a new order that names no label, or the blueprint's default (a form can send it untouched), gets the platform's label;
  - an order that names any other label keeps it;
  - an update is touched only when the order already carries the platform's label and the new object carries the default or none:
    the same file applied again would otherwise set the default back on a running installation. An existing order's stored label is
    therefore never changed by this policy.
Called with (list $key $value). Emits the policy and its binding; MutatingAdmissionPolicy is served from Kubernetes 1.36.
*/}}
{{- define "selfservice-krateo.openstackNodeLabel" -}}
{{- $key := index . 0 -}}
{{- $value := index . 1 -}}
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata:
  name: krateo-openstack-order-node-label
spec:
  failurePolicy: Fail
  reinvocationPolicy: Never
  matchConstraints:
    resourceRules:
      - apiGroups: ["composition.krateo.io"]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["openstacks"]
  matchConditions:
    - name: new-or-carries-the-platform-label
      expression: >-
        request.operation == "CREATE" ||
        (has(oldObject.spec) && has(oldObject.spec.scheduling) && oldObject.spec.scheduling != null &&
        has(oldObject.spec.scheduling.controlPlaneNodeLabel) && oldObject.spec.scheduling.controlPlaneNodeLabel != null &&
        oldObject.spec.scheduling.controlPlaneNodeLabel.key == {{ $key | toJson }} &&
        oldObject.spec.scheduling.controlPlaneNodeLabel.value == {{ $value | toJson }})
    - name: names-no-other-label
      expression: >-
        !has(object.spec) || !has(object.spec.scheduling) || object.spec.scheduling == null ||
        !has(object.spec.scheduling.controlPlaneNodeLabel) || object.spec.scheduling.controlPlaneNodeLabel == null ||
        (object.spec.scheduling.controlPlaneNodeLabel.key == "openstack-control-plane" &&
        object.spec.scheduling.controlPlaneNodeLabel.value == "enabled")
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        expression: >-
          (!has(object.spec) ? [JSONPatch{op: "add", path: "/spec", value: {}}] : []) +
          (!has(object.spec) || !has(object.spec.scheduling) || object.spec.scheduling == null
            ? [JSONPatch{op: "add", path: "/spec/scheduling", value: {}}] : []) +
          [JSONPatch{op: "add", path: "/spec/scheduling/controlPlaneNodeLabel", value: {"key": {{ $key | toJson }}, "value": {{ $value | toJson }}}}]
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata:
  name: krateo-openstack-order-node-label
spec:
  policyName: krateo-openstack-order-node-label
{{- end -}}
