# Generates the write-back MutatingPolicy under test. Sourced. Shape follows the production write-back
# (trigger: UPDATE jobs/status of a labelled Job reaching Complete/Failed; target: one ConfigMap by name, ApplyConfiguration;
# the seam: variable verdictInput). Only the seam differs between the two sources:
#   http      verdictInput := http.Get(url, headers) with the Basic header built from a Secret read by resource.Get
#   platform  verdictInput := a ConfigMap written by a platform Job, read by resource.Get
policy_yaml() {   # policy_yaml <name> <source: http|platform> <background: true|false>
  local name=$1 source=$2 bg=$3 seam
  if [ "$source" = http ]; then
    seam=$(cat <<'S'
    - name: endpointSecret
      expression: >-
        dyn(resource.Get("v1", "secrets", "krateo-system", "verdict-endpoint"))
    - name: basic
      expression: >-
        "Basic " + base64.encode(bytes(string(base64.decode(variables.endpointSecret.data.username)) + ":" + string(base64.decode(variables.endpointSecret.data.password))))
    - name: verdictInput
      expression: >-
        (variables.already || variables.finishedAt == "") ? null
        : dyn(http.Get("http://verdict-stub.verdict-stub.svc:8123/sandbox-verdict?param_run_id=" + variables.runId + "&param_blueprint=" + variables.blueprint,
                       {"Authorization": variables.basic}))
S
)
  else
    seam=$(cat <<'S'
    - name: platformVerdict
      expression: >-
        dyn(resource.Get("v1", "configmaps", "verdict-platform", "sandbox-verdict-" + variables.runId))
    - name: verdictInput
      expression: >-
        (variables.already || variables.finishedAt == "") ? null
        : dyn({"verdict": dyn(variables.platformVerdict.data["verdict"]),
               "reasons": dyn(variables.platformVerdict.data["reasons"] == "" ? dyn([]) : dyn([variables.platformVerdict.data["reasons"]])),
               "run_id": dyn(variables.platformVerdict.data["run_id"]), "blueprint": dyn(variables.platformVerdict.data["blueprint"])})
S
)
  fi
  cat <<YAML
apiVersion: policies.kyverno.io/v1
kind: MutatingPolicy
metadata:
  name: $name
spec:
  evaluation:
    mutateExisting:
      enabled: true
    background:
      enabled: $bg
  matchConstraints:
    resourceRules:
      - apiGroups: [batch]
        apiVersions: [v1]
        operations: [UPDATE]
        resources: [jobs/status]
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: sbx-jobs
  matchConditions:
    - name: is-runner-job
      expression: >-
        object.metadata.?labels[?"krateo.io/sandbox-run-id"].hasValue() && object.metadata.?labels[?"krateo.io/sandbox-blueprint"].hasValue()
    - name: has-ended
      expression: >-
        has(object.status) && has(object.status.conditions)
        && object.status.conditions.exists(c, (c.type == "Complete" || c.type == "Failed") && c.status == "True")
  targetMatchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [UPDATE]
        resources: [configmaps]
        resourceNames: [blueprint-rollout]
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: krateo-system
  variables:
    - name: job
      expression: >-
        dyn(resource.Get("batch/v1", "jobs", request.namespace, request.name))
    - name: runId
      expression: >-
        variables.job.?metadata.labels[?"krateo.io/sandbox-run-id"].orValue("")
    - name: blueprint
      expression: >-
        variables.job.?metadata.labels[?"krateo.io/sandbox-blueprint"].orValue("")
    - name: conditions
      expression: >-
        variables.job != null && variables.job.?status.conditions.hasValue() ? dyn(variables.job.status.conditions) : dyn([])
    - name: ended
      expression: >-
        variables.conditions.filter(c, (c.type == "Complete" || c.type == "Failed") && c.status == "True")
    - name: complete
      expression: variables.ended.exists(c, c.type == "Complete")
    - name: finishedAt
      expression: >-
        size(variables.ended) > 0 ? string(variables.ended[0].?lastTransitionTime.orValue("")) : ""
    # Idempotence: the first evaluation of a run wins; a repeat update of the same Job neither calls nor writes.
    - name: rollout
      expression: >-
        dyn(resource.Get("v1", "configmaps", "krateo-system", "blueprint-rollout"))
    - name: already
      expression: >-
        variables.rollout.?data[?variables.blueprint + ".last-test"].orValue("").contains(";" + variables.runId + ";")
$seam
    - name: isMap
      expression: >-
        variables.verdictInput != null && type(variables.verdictInput) == map
    - name: echoOk
      expression: >-
        variables.isMap && variables.verdictInput.?statusCode.orValue(200) == 200 && variables.verdictInput.?run_id.orValue("") == variables.runId && variables.verdictInput.?blueprint.orValue("") == variables.blueprint
    - name: passed
      expression: >-
        variables.complete && variables.echoOk && variables.verdictInput.?verdict.orValue("") == "pass" && size(variables.verdictInput.?reasons.orValue([])) == 0
    # Spike only: what http.Get handed back, so the result can be read from the ConfigMap.
    - name: diag
      expression: >-
        !variables.complete ? "n/a"
        : variables.verdictInput == null ? "null"
        : "status=" + string(variables.verdictInput.?statusCode.orValue(-1)) + ("body" in variables.verdictInput ? ",wrapped-nonobject-body" : ",object-body")
    - name: lastTest
      expression: >-
        variables.passed ? "Passed;" + variables.runId + ";" + variables.finishedAt
        : "Failed;" + variables.runId + ";" + variables.finishedAt + ";verdict-unavailable"
    - name: write
      expression: >-
        !variables.already && variables.finishedAt != "" && variables.blueprint != ""
  mutations:
    - patchType: ApplyConfiguration
      applyConfiguration:
        expression: >-
          variables.write
          ? Object{
              data: {
                variables.blueprint + ".last-test": variables.lastTest,
                variables.blueprint + ".diag": variables.diag
              }
            }
          : Object{}
YAML
}
