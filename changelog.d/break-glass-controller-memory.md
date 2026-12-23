### Fixed
- **The break-glass controller no longer risks being killed for memory when it is needed most.** Its memory request is 128Mi (was 32Mi), its limit 256Mi (was 128Mi) and its CPU request 50m (was 10m), against a measured peak of 108 MiB with hardly any use; the values stay adjustable. This restarts the controller once.
