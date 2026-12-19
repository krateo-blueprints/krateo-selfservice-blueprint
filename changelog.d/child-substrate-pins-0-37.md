### Security
- **Child platforms move to vcluster 0.37.9 with newer, digest-pinned Kubernetes, etcd and CoreDNS.** The `vcluster` CompositionDefinition
  chart pin moves from 0.36.0 to 0.37.9 (vcluster's current long-term line; 0.36 is out of support) and the blueprint now emits
  `composition.krateo.io/v0-37-9`, which `selfservice-status` reads. `child-platform-profile` pins the child's virtual Kubernetes at
  v1.36.8 (was v1.36.0), etcd at 3.6.18-0 (was 3.6.8-0, with three advisories fixed in 3.6.9 to 3.6.14) and CoreDNS at 1.15.0 (was 1.14.2,
  with nine high advisories), each by version and digest. Existing children upgrade in place when their `Vcluster` is re-applied at the new
  version: the control plane and etcd restart once, data and the in-child namespaces are kept. The CompositionDefinition pin is owned by
  the installer and must be rolled first, because the blueprint's `Vcluster` kind is only served at `v0-37-9` once it is.
