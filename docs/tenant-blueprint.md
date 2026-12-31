# Teams inside a platform: the `tenant` blueprint

For a platform that has its own tenants. An administrator creates a team; its members can create the blueprints that team was given, in the
team's own namespace, and nothing else. The limit is a Kubernetes Role, so it holds for the portal, `kubectl` and any other client alike.

## The form

| Field | Meaning |
|---|---|
| `team` | The team's name. Its namespace is `team-<team>`. It can't be changed, can't start with `x-` or contain `-x-`, and the namespace must not exist yet. |
| `members` | `[{name: <user name>}]`. May be empty. |
| `services` | Resource plurals of composition kinds (group `composition.krateo.io`), for example `webapps`. May be empty: nothing can be created. Never `*`, never one of the platform's own kinds. |
| `quota` | The namespace's ResourceQuota: pods, CPU and memory requests and limits, volume claims, Services. |

## What it creates

The namespace (Pod Security `baseline`), a ResourceQuota, a LimitRange, a ConfigMap `team-members`, and, when at least one service is listed,
the Role `team-member` with one RoleBinding for the members. Nothing outside the namespace, and no ClusterRole.

## Who is a member

A name is bound only after the platform has given that person a namespace of their own at sign-in (tenant onboarding writes the annotation
`krateo.io/tenant-username` on it), and only while that namespace is not marked `identity.krateo.io/access: none`. Until then the name stands
under `waitingForFirstSignIn` in the ConfigMap `team-members` (or under `accessClosed`, if their access is closed). A name nobody has signed in with is never bound. The person is picked up at a later
reconcile of the team, without an edit.

## Which blueprints to give

Give a team blueprints whose resources all stay inside the order's namespace: those are the ones its quota counts. The blueprint's
`krateo.io/creates` annotation and a render of its chart show what it creates.

Taking a service away stops the members from creating, changing and deleting orders of that kind; they can still read them, and the ConfigMap
names the kind under `noLongerGiven`. What runs keeps running until an administrator deletes it. Deleting the team deletes its namespace and everything in it.

## Removing a person

Removing a name from `members` removes that person's access to the team. When somebody leaves, do both: end their sign-in and take the name
out of `members`.
