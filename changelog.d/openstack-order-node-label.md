### Added
- **A platform can name the node label of Openstack orders made inside its customer platforms** (profile
  `childKrateo.openstack.controlPlaneNodeLabel`, for example `kubernetes.io/os` / `linux` where nobody can label the
  nodes). It is absent by default and nothing changes until it is set. Setting it restarts each existing customer
  platform's control plane once. A new order that names no label of its own gets it; applying the same file again keeps
  it; orders that exist are not changed.
