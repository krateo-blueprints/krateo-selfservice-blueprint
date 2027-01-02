### Fixed
- **trial-reaper: only a tenant whose user is proven to be a person and no administrator is torn down.** The reaper recognises an
  administrator or a machine also when the `<user>-clientconfig` Secret was recreated since the namespace was generated, and, with
  the new value `peopleNamespace`, by the user's Person object as well. When nothing proves who the user is, the namespace stays and
  every pass reports it (`NOT torn down, an administrator decides`); before, it followed the trial rules. A namespace made by hand,
  without a user, ends only by its own annotation `trial.krateo.io/duration-hours`. See the trial-reaper README.
  A session without a list of groups proves nothing either. The end of every pass says how many expired namespaces were kept.
