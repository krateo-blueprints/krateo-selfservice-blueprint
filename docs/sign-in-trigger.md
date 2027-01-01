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
- A sign-in through OpenID Connect without `status.account` creates no tenant namespace; an existing one stays as it is. The comparison
  names the reason (`account-missing`); without it, the Person object shows strategy `oidc` and no `account`. `oauth`, `basic` and `ldap` never have an account and are treated as with `secret`.
- A tenant namespace that carries an account id is not changed by a sign-in that names no account. It gets no conflict mark either.
- A username of more than 50 characters works. With `secret` it does not.
- A tenant namespace that is being deleted is not completed.
- The layouts' clean-up still asks whether the session Secret exists, for objects of both triggers. A missing Person object removes nothing.

## Somebody gets no area

With `person`, look at the person's object in `person.namespace`. Its name is `person-` and the first 16 characters of the SHA-256 of the username;
`spec.username` says whose it is. Three things, in this order:

1. **`status.strategy` and `status.account`.** With strategy `oidc` there must be an account (`issuer` and `id`), or no area is created. Missing for
   everybody: authn runs without `people.includeAccount: true`. Missing for one person: the identity provider sent no usable id.
2. **The label `authn.krateo.io/username-label`.** Without it the policies never see the person.
3. **`status.credentialUntil` and `status.signInEnded`.** The time must be in the future and the second must be there and `false`. Otherwise the person signs in again.

If all three are right, `status.state` must be `Active`, `status.principal` `human`, and `status.issuedGroups` must hold the tenants' group. An area that
exists but belongs to another username, has no access, or carries the mark of a deleted account isn't completed either.

## Person objects missing, and after a restore

A missing Person object means "unknown", not "gone": a write may have failed and is repeated, the last sign-in may be older than authn 0.67.0, or a
restore is under way. Nothing generated is deleted or changed because of it; only nothing new is created until the object is there.

A Person object that was deleted and made again, by a restore for example, has another uid. Kyverno then no longer updates what it generated from the
earlier one, and reports nothing: an edited quota doesn't arrive, and the mark of a deleted account isn't written. So after a restore of the people
namespace, when authn has logged `people reconcile done`, run the job once in both charts: `relabel.target: person`, `relabel.mode: apply` and a
higher `relabel.run`. Then set `relabel.mode: "off"`.

Restore the session Secrets too, or before the Person objects: the layouts' clean-up removes the saved layout of a person whose Person object
exists and whose session Secret doesn't. That is so with both triggers.

## Change from `secret` to `person`

Kyverno updates an object it generated only while the label `generate.kyverno.io/trigger-uid` names today's trigger. So existing objects must be
relabelled after the change, or they are never updated again. Do each step in both charts.

1. **Compare.** Wait until authn has logged `people reconcile done`. Set `person.namespace`, `compare.enabled: true` and `relabel.mode: report`.
   Two more policies record what each trigger would do, one ConfigMap per person, in `compare.namespace`. They change no tenant namespace and no
   layout. When the records are there, raise `relabel.run` and read the log of the Job `...-relabel-report-...`.
2. **Read the result.** `EXPLAINED` lines are the intended differences listed above. Continue only with `0 UNEXPLAINED` and `0 failed`, and with every
   `LEFT` line understood: that object will not follow.
3. **Change.** Set `trigger: person` and `compare.enabled: false`. `relabel.mode: apply` may be set in the same step.
4. **Check.** The Job's last line says how many objects it changed. Run it again with a higher `relabel.run`: it must find `0 changed`.
   Then set `relabel.mode: "off"`.
5. **Rights, last.** When no other policy on the cluster starts from a Secret or reads one, set `kyvernoRbac.backgroundControllerSecretRead: false` and
   `kyvernoRbac.reportsControllerSecretRead: false`, and restart both Kyverno controllers.

### What the job may do

It changes the six labels `generate.kyverno.io/trigger-*`, and only where the policy name, the old trigger and the username name exactly one
new trigger. Kubernetes lets an account change a Role's labels only if it holds the rights in that Role, so the job's account holds them while the
mode is `apply`. An admission policy that comes with it refuses everything but a change of those labels, deletes included.

Helm creates that admission policy after the Job. So before its first change the job asks for a change that must be refused (a dry run), until the policy
has refused it five times in a row. If that hasn't happened after two minutes it ends with code 2 and has changed nothing: raise `relabel.run`.

The job's log names tenant namespaces, and so usernames. It goes wherever the cluster's logs go.

`NO LABEL person-...` names a Person object without the label `authn.krateo.io/username-label`. The policies never see such a person, a retired
one included. The job then ends with code 1.

The comparison's records name usernames too. They live in `compare.namespace`, which each chart creates for itself: give the two charts two different
namespaces (the defaults are), because Helm refuses one that another release owns. With `compare.enabled: false` the namespace is removed, and the records with it.

## Way back

Set the Secret rights to `true` again, then `trigger: secret` with `relabel.target: secret` and `relabel.mode: apply`. Leave `person.namespace` set until the
job is done, so that the layouts' clean-up knows both triggers. The session Secrets were never touched.

Towards `secret` the job's account may `get` every Secret in `krateo-system` by name, because it needs the uid of each session Secret (it asks for nothing
else). Set `relabel.mode: "off"` at once when the job has ended: that removes the account and its rights.
