### Added
- **An instance whose host name is already in use on the platform is refused.** A new instance takes `<instanceName>.<domain>` and
  `*.<instanceName>.<domain>`, so the names of the platform's own hosts, `www`, `mail` and `api` are no longer accepted as
  `instanceName` for a new instance. The platform key `reserved-host-names` replaces that list. An instance whose own Gateway already
  serves its host name is not affected.
