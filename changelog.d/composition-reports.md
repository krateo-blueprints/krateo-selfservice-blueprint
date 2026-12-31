### Added
- **A blueprint can show small reports in its instance's status inside a customer platform.** It renders a ConfigMap with the label
  `krateo.io/composition-report: <kind>` and the keys `state`, `message` and `notHeld`; the instance then carries `status.reports` and
  `status.reportsOmitted`, bounded and as plain text. No RESTAction or rights of its own are needed. The group of the blueprint's
  controller may now list ConfigMaps in the namespace of its instances. See `docs/composition-images.md`.
