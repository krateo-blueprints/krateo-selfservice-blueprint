### Added
- **The break-glass controller can write one audit record for each step of a Grant.** With `controller.audit.endpoint` set to the
  platform's OpenTelemetry collector (OTLP/HTTP), every request, approval, denial, revocation and end of a Grant becomes one log record
  in the platform's audit record shape: the controller as the actor, the person the grant is for, who took the step, the scope's name,
  whether the scope allows changes or only viewing, the namespace of a namespaced scope, when the access starts and ends (RFC 3339), and
  whether a reason was given (never the reason itself). All records of a grant share one request id. The steps are read from the Grant
  on every pass and the Grant remembers in `status.audit` which ones the collector accepted, so a restart or several steps between two
  passes lose nothing; a step is sent again until it is accepted, always with the same request id, phase and action. Only an answer
  that is an OTLP JSON object rejecting no record counts as accepted. When the collector rejects part of a request, the grants are sent
  again one by one, so only the grant with the rejected record stays unsent; repeated failures make the controller wait longer between
  tries (doubling up to `controller.audit.backoffMaxSeconds`, default 300s). Revocation and expiry never wait for the collector: the
  records are sent after them, each send is limited to a few seconds, and records that could not be sent are counted in the
  controller's pass line. Each record says where its time comes from (`krateo.audit.time_source`: stored on the Grant, observed by the
  controller, or unknown); a step that was already on a Grant before the records were on has no time on its record rather than today's.
  Off by default: with no endpoint nothing is sent and nothing is written. Even then the CRD gains the optional `status.audit` field
  (and a `Recorded` column in `kubectl get grants -o wide`), the grant policy refuses `status.audit` to everybody but the controller,
  and the controller restarts once on upgrade because its script changed. The action names, `krateo.audit.time_source` and the keys
  under `krateo.audit.acted_by.` and `krateo.audit.grant.` are planned for audit v0.32.0. A scope may now declare `access: view` or
  `access: change` for its records.
