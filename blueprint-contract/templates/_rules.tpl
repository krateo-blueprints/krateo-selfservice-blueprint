{{- /*
The descriptor rules, once. Rendered into BOTH descriptor policies (the Audit policy for descriptors anywhere, and the
sandbox policy that Denies in a stamped run namespace), so a descriptor is judged by the same expressions wherever it
is read. A policy that includes them defines the variable `raw` (the blueprintContract.yaml text, or '' when there is
none) before the variables.

Every message names its rule by a stable id in square brackets, `blueprint-contract[<id>]: ...`. The sandbox runner
reads the id out of a Kyverno denial and reports it as the reason install:contract:<id>, so an id is never reused or
renamed; a new rule gets a new id. The ids, in order: parse, version-v2, sections-missing, rolemapping, capabilities,
ticketing-queue, usage-metrics, health-https, ticketing-queue-annotation (docs/blueprint-contract.md, "Rule ids"). The runner's table of known ids is
tested against this file.
*/}}
{{- define "blueprint-contract.variables" }}
    # The descriptor is YAML (the blueprint contract stanza itself: version, blueprint, identity, ...). Text that is not
    # empty but is malformed YAML is an evaluation error, which CEL cannot catch.
    - name: doc
      expression: >-
        variables.raw.trim() != '' ? yaml.parse(variables.raw) : {}
    - name: isMap
      expression: type(variables.doc) == map
    # A parsed, non-empty mapping: the other rules apply only to one.
    - name: one
      expression: variables.isMap && variables.doc.size() > 0
    - name: c
      expression: "variables.one ? variables.doc : {}"
    - name: roles
      expression: "['org-admin', 'tenant-admin', 'operator', 'read-only', 'auditor', 'tenant-reader']"
    - name: sections
      expression: "['version', 'blueprint', 'identity', 'roleMapping', 'capabilities', 'sso', 'usage', 'health', 'tagging', 'ticketing']"
    - name: roleMapping
      expression: >-
        'roleMapping' in variables.c && type(variables.c.roleMapping) == list ? variables.c.roleMapping : []
    - name: capabilities
      expression: >-
        'capabilities' in variables.c && type(variables.c.capabilities) == list ? variables.c.capabilities : []
    - name: capNames
      expression: >-
        variables.capabilities.filter(x, type(x) == map && 'name' in x && type(x.name) == string).map(x, x.name)
    - name: metrics
      expression: >-
        'usage' in variables.c && type(variables.c.usage) == map && 'metrics' in variables.c.usage &&
        type(variables.c.usage.metrics) == list ? variables.c.usage.metrics : []
    - name: metricNames
      expression: >-
        variables.metrics.filter(m, type(m) == map && 'name' in m && type(m.name) == string).map(m, m.name)
    - name: health
      expression: >-
        'health' in variables.c && type(variables.c.health) == map ? variables.c.health : {}
    - name: ticketing
      expression: >-
        'ticketing' in variables.c && type(variables.c.ticketing) == map ? variables.c.ticketing : {}
    - name: queueValue
      expression: >-
        variables.ticketing.?routing.orValue({}).?queue.orValue('') != '' && type(variables.ticketing.?routing.orValue({}).?queue.orValue('')) == string ?
        string(variables.ticketing.routing.queue) : ''
    - name: hasQueueAnnotation
      expression: >-
        has(object.metadata.annotations) && 'krateo.io/ticketing-queue' in object.metadata.annotations
    - name: queueAnnotation
      expression: >-
        variables.hasQueueAnnotation ? object.metadata.annotations['krateo.io/ticketing-queue'] : ''
{{- end }}
{{- define "blueprint-contract.validations" }}
    - expression: variables.raw.trim() != '' && variables.isMap && variables.doc.size() > 0
      message: "blueprint-contract[parse]: blueprintContract.yaml must be present and be one YAML mapping (the contract)."
    - expression: >-
        !variables.one || variables.c.?version.orValue('') == 'v2'
      message: "blueprint-contract[version-v2]: the contract version must be v2."
    - expression: >-
        !variables.one || variables.sections.all(s, s in variables.c)
      message: "blueprint-contract[sections-missing]: every contract section must be present: version, blueprint, identity, roleMapping, capabilities, sso, usage, health, tagging, ticketing."
    - expression: >-
        !variables.one || (variables.roleMapping.size() >= 1 && variables.roleMapping.all(e, type(e) == map &&
        'cmpRole' in e && type(e.cmpRole) == string && 'nativeRole' in e && type(e.nativeRole) == string && e.nativeRole != '' &&
        (e.cmpRole in variables.roles || e.cmpRole in variables.capNames)))
      message: "blueprint-contract[rolemapping]: roleMapping needs at least one entry, each with a nativeRole and a cmpRole that is a predefined role (org-admin, tenant-admin, operator, read-only, auditor, tenant-reader) or a capability this descriptor declares."
    - expression: >-
        !variables.one || (variables.capabilities.size() >= 1 && variables.capabilities.all(x, type(x) == map &&
        (!('aggregateTo' in x) || (type(x.aggregateTo) == list && x.aggregateTo.all(r, r in variables.roles)))))
      message: "blueprint-contract[capabilities]: capabilities needs at least one entry, and a capability's aggregateTo may name only the predefined roles (org-admin, tenant-admin, operator, read-only, auditor, tenant-reader)."
    - expression: >-
        !variables.one || (variables.ticketing.?routing.orValue({}).?queue.orValue('') != '' &&
        type(variables.ticketing.?routing.orValue({}).?queue.orValue('')) == string)
      message: "blueprint-contract[ticketing-queue]: ticketing.routing.queue is required, so that no ticket lands unrouted."
    - expression: >-
        !variables.one || (variables.metrics.size() >= 1 && variables.metrics.all(m, type(m) == map &&
        'name' in m && type(m.name) == string && m.name.matches('^[a-z0-9]+([._][a-z0-9]+)*$') &&
        'unit' in m && type(m.unit) == string && m.unit != '' &&
        'kind' in m && m.kind in ['gauge', 'counter', 'capacity']) &&
        variables.metricNames.all(n, variables.metricNames.filter(x, x == n).size() == 1))
      message: "blueprint-contract[usage-metrics]: usage.metrics needs at least one metric; each has a unique lowercase name (words joined by . or _), a unit, and a kind of gauge, counter or capacity."
    - expression: >-
        !variables.one || !(variables.health.?source.orValue({}).?type.orValue('') == 'endpoint') ||
        variables.health.source.?endpoint.orValue('').startsWith('https://')
      message: "blueprint-contract[health-https]: a health source of type endpoint needs an https:// endpoint."
    - expression: >-
        !variables.one || (variables.hasQueueAnnotation ?
        (variables.queueValue != '' && variables.queueAnnotation == variables.queueValue && variables.queueAnnotation.matches('^[a-z0-9_-]{1,63}$')) :
        ({{ not .Values.descriptor.queueAnnotationRequired }} || variables.queueValue == ''))
      messageExpression: >-
        !variables.hasQueueAnnotation ? 'blueprint-contract[ticketing-queue-annotation]: ticketing.routing.queue is set but the annotation krateo.io/ticketing-queue is missing.' :
        variables.queueValue == '' ? 'blueprint-contract[ticketing-queue-annotation]: the annotation krateo.io/ticketing-queue is set but ticketing.routing.queue is not.' :
        variables.queueAnnotation != variables.queueValue ? 'blueprint-contract[ticketing-queue-annotation]: the annotation krateo.io/ticketing-queue must equal ticketing.routing.queue.' :
        'blueprint-contract[ticketing-queue-annotation]: the annotation krateo.io/ticketing-queue must be 1 to 63 characters of a-z, 0-9, _ or -.'
{{- end }}
