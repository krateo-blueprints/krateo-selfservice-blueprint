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
earlier one, and reports nothing: an edited quota doesn't arrive there. Nothing is deleted. Kyverno lets nobody else change the labels that name the
trigger, so this can't be repaired on the existing objects: with `person`, restore the people namespace only when it can't be avoided.

Restore the session Secrets too, or before the Person objects: the layouts' clean-up removes the saved layout of a person whose Person object
exists and whose session Secret doesn't. That is so with both triggers.

## Objects that exist already

Kyverno updates an object it generated only while the label `generate.kyverno.io/trigger-uid` names today's trigger, and from Kyverno 1.19.2
on only Kyverno itself may change that label. So after a change of `trigger`, in either direction:

- nothing is deleted, and nobody loses an area or a layout;
- tenant namespaces and layouts that exist stay as they are and are **no longer updated**: a changed quota, role or annotation doesn't arrive there;
- only what is created afterwards follows the new trigger.

Use `person` on a platform that has no tenant namespaces yet. Where there are some, leave `secret`. If `trigger` was changed there by mistake, set it back:
what was generated before the change is updated again at the person's next sign-in, as long as their session Secret is still the same object.

## Turn `person` on

Do each step in both charts.

1. Install authn's definitions, then authn with the values above, and wait until it has logged `people reconcile done`.
2. If Kyverno was started before authn's definitions were installed, restart its background controller. It learns new kinds only when it starts; until
   then it sees people who sign in, but not those who were there before.
3. Set `person.namespace` and `trigger: person`.
4. **Rights, last.** When no other policy on the cluster starts from a Secret or reads one, set `kyvernoRbac.backgroundControllerSecretRead: false` and
   `kyvernoRbac.reportsControllerSecretRead: false` in both charts, and restart both Kyverno controllers.

If a setting is missing, the render stops and names it. Installed through core-provider, the composition's condition `ChartRenderable` says only which
template refused; the sentence itself is in the output of `helm template` or `helm upgrade --dry-run=server` with the same values.

## Compare the two triggers

`compare.enabled: true` with `person.namespace` adds two policies that record what each trigger would do, one ConfigMap per person and trigger, in
`compare.namespace`. They change no tenant namespace and no layout. The records are named `secret-...` and `person-...` with the same ending for the same
person, and carry the label `krateo.io/trigger-compare`. This lists the people whose two records differ, or who have only one:

```sh
kubectl get configmaps -n krateo-onboarding-compare -l krateo.io/trigger-compare -o json | jq -r '
  .items | group_by(.metadata.name | sub("^(secret|person)-"; ""))[]
  | select(length != 2 or .[0].data != .[1].data)
  | map(.metadata.labels["krateo.io/trigger-compare"] + ": " + (.data | tojson)) | join("\n") + "\n"'
```

A difference is expected where "What is different with `person`" names it; `reason` says which rule it was. The records name usernames. Each chart creates
its own namespace for them: give the two charts two different ones (the defaults are), because Helm refuses one that another release owns. With
`compare.enabled: false` the namespace is removed, and the records with it.
