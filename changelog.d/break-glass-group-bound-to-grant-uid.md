### Changed
- **The break-glass group is now bound to the Grant's uid.** While a Grant is Active, the controller binds the group
  `krateo:pam:<grant>:<uid>` (the live Grant's `metadata.uid`) instead of `krateo:pam:<grant>`, in a binding named `pam-<grant>-<uid>`, so
  a Grant deleted and re-created under the same name is a different group and a client certificate copied from the old one matches no
  binding. The controller also sweeps bindings whose grant is gone or has another uid (it now holds `list` on bindings). The old group
  shape is bound and accepted nowhere. The group prefix is the new value `certGroupPrefix` (default `krateo:pam:`, must begin with it), which MUST equal the identity service's `pam.certGroupPrefix`. The Secret `pam-<grant>` and the Grant CRD are unchanged.
