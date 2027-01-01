# What starts tenant-onboarding and user-layouts

Both charts react to a sign-in. The value `trigger` says to which object:

| `trigger` | Object |
|---|---|
| `secret` (default) | the session Secret `<username>-clientconfig` in `krateo-system` |
| `person` | authn's Person object (`people.person.authn.krateo.io`) |

With `person` the policies need fewer rights. What is generated is the same text in both cases. A change of the value deletes nothing.

## Before you use `person`

- authn 0.122.0 or later, its chart `authn-crds` first.
- authn's values `people.namespace`, `people.includeGroups: true` and `people.includeAccount: true`.
- Here, in both charts: `person.namespace` (the same namespace), and `person.authnNamespace` / `person.authnConfigMap` if authn is not
  installed as `authn` in `krateo-system`.

The render reads these settings on the cluster and stops with one sentence if one is missing. The release then stays as it was.
`helm template` has no cluster and can't check them.

## What is different with `person`

- Only a Person object of a human in state `Active` counts. For anybody else nothing is evaluated, and what exists stays as it is.
- A tenant namespace, or a layout, that does not exist yet is created only while the sign-in is known to be open:
  `status.credentialUntil` is in the future and `status.signInEnded` is present and `false`. A missing value is unknown, and unknown creates nothing.
- A sign-in through OpenID Connect without `status.account` creates no tenant namespace.
- A tenant namespace that carries an account id is not changed by a sign-in that names no account. It gets no conflict mark either.
- A username of more than 50 characters works. With `secret` it does not.
- A tenant namespace that is being deleted is not completed.
- The layouts' clean-up still asks whether the session Secret exists, for objects of both triggers. A missing Person object removes nothing.
