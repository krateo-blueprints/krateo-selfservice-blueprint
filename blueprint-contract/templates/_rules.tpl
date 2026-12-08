{{- /*
The descriptor rules, once. Rendered into BOTH policies (the descriptor policy and the registration policy), so a
descriptor is judged by the same expressions wherever it is read. A policy that includes them defines the variable
`raw` (the descriptor.json text, or '' when there is none) before the variables, and puts its own validations before
the shared ones.
*/}}
{{- define "blueprint-contract.variables" }}
    # Text that does not look like a JSON object is never parsed (it fails the first rule). Text that looks like one but
    # is malformed is an evaluation error, which CEL cannot catch.
    - name: looksObject
      expression: variables.raw.trim().startsWith('{') && variables.raw.trim().endsWith('}')
    - name: doc
      expression: >-
        variables.looksObject ? json.unmarshal(variables.raw) : {}
    - name: isMap
      expression: type(variables.doc) == map
    - name: hasV2
      expression: variables.isMap && 'blueprintContract' in variables.doc
    - name: hasV1
      expression: variables.isMap && 'serviceContract' in variables.doc
    - name: one
      expression: variables.hasV2 != variables.hasV1
    # The one contract stanza, or {} when there is not exactly one or it is not an object.
    - name: c
      expression: >-
        variables.one && type(variables.hasV2 ? variables.doc['blueprintContract'] : variables.doc['serviceContract']) == map ?
        (variables.hasV2 ? variables.doc['blueprintContract'] : variables.doc['serviceContract']) : {}
    - name: roles
      expression: "['org-admin', 'tenant-admin', 'operator', 'read-only', 'auditor', 'tenant-reader']"
    - name: sections
      expression: >-
        variables.hasV2 ?
        ['version', 'blueprint', 'identity', 'roleMapping', 'capabilities', 'sso', 'usage', 'health', 'tagging', 'ticketing'] :
        ['version', 'service', 'identity', 'roleMapping', 'capabilities', 'sso', 'usage', 'health', 'tagging', 'ticketing']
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
{{- end }}
{{- define "blueprint-contract.validations" }}
    - expression: variables.looksObject && variables.isMap
      message: "blueprint-contract: descriptor.json must be present and be one JSON object."
    - expression: variables.one
      message: "blueprint-contract: the descriptor must carry exactly one of blueprintContract (v2) or serviceContract (legacy v1)."
    - expression: >-
        !variables.one || (variables.hasV2 ? variables.c.?version.orValue('') == 'v2' : variables.c.?version.orValue('') == 'v1')
      message: "blueprint-contract: blueprintContract.version must be v2 (legacy serviceContract.version must be v1)."
    - expression: >-
        !variables.one || variables.sections.all(s, s in variables.c)
      message: "blueprint-contract: every contract section must be present: version, blueprint (legacy: service), identity, roleMapping, capabilities, sso, usage, health, tagging, ticketing."
    - expression: >-
        !variables.one || (variables.roleMapping.size() >= 1 && variables.roleMapping.all(e, type(e) == map &&
        'cmpRole' in e && type(e.cmpRole) == string && 'nativeRole' in e && type(e.nativeRole) == string && e.nativeRole != '' &&
        (e.cmpRole in variables.roles || e.cmpRole in variables.capNames)))
      message: "blueprint-contract: roleMapping needs at least one entry, each with a nativeRole and a cmpRole that is a predefined role (org-admin, tenant-admin, operator, read-only, auditor, tenant-reader) or a capability this descriptor declares."
    - expression: >-
        !variables.one || (variables.capabilities.size() >= 1 && variables.capabilities.all(x, type(x) == map &&
        (!('aggregateTo' in x) || (type(x.aggregateTo) == list && x.aggregateTo.all(r, r in variables.roles)))))
      message: "blueprint-contract: capabilities needs at least one entry, and a capability's aggregateTo may name only the predefined roles (org-admin, tenant-admin, operator, read-only, auditor, tenant-reader)."
    - expression: >-
        !variables.one || (variables.ticketing.?routing.orValue({}).?queue.orValue('') != '' &&
        type(variables.ticketing.?routing.orValue({}).?queue.orValue('')) == string)
      message: "blueprint-contract: ticketing.routing.queue is required, so that no ticket lands unrouted."
    - expression: >-
        !variables.one || (variables.metrics.size() >= 1 && variables.metrics.all(m, type(m) == map &&
        'name' in m && type(m.name) == string && m.name.matches('^[a-z0-9]+([._][a-z0-9]+)*$') &&
        'unit' in m && type(m.unit) == string && m.unit != '' &&
        'kind' in m && m.kind in ['gauge', 'counter', 'capacity']) &&
        variables.metricNames.all(n, variables.metricNames.filter(x, x == n).size() == 1))
      message: "blueprint-contract: usage.metrics needs at least one metric; each has a unique lowercase name (words joined by . or _), a unit, and a kind of gauge, counter or capacity."
    - expression: >-
        !variables.one || !(variables.health.?source.orValue({}).?type.orValue('') == 'endpoint') ||
        variables.health.source.?endpoint.orValue('').startsWith('https://')
      message: "blueprint-contract: a health source of type endpoint needs an https:// endpoint."
{{- end }}
