---
type: Decision
title: Teams inside a platform (the tenant blueprint)
description: The tenant chart gives a team on a platform its own namespace with a quota, its members, and the list of blueprints they may create there. The limit is a Kubernetes Role, so it holds for the portal, kubectl and any other client.
tags: [tenant, team, blueprint, rbac, quota, namespace]
timestamp: 2027-01-02T00:00:00Z
---

# Teams inside a platform: the `tenant` blueprint

For a platform that has its own tenants. An administrator creates a team; its members can create the blueprints that team was given, in the
team's own namespace, and nothing else. The limit is a Kubernetes Role, so it holds for the portal, `kubectl` and any other client alike.

## The form

| Field | Meaning |
|---|---|
| `team` | The team's name. Its namespace is `team-<team>`. It can't be changed, can't start with `x-` or contain `-x-`, and the namespace must not exist yet. |
| `members` | `[{name: <user name>}]`. May be empty. |
| `services` | Resource plurals of composition kinds (group `composition.krateo.io`), for example `webapps`. Only a blueprint whose CompositionDefinition is in the namespace `krateo-catalog` is given; any other name gives nothing and stands under `notOffered` in the ConfigMap `team-members`, while the rest of the form still applies. May be empty: nothing can be created. Never `*`. |
| `quota` | The namespace's ResourceQuota: pods, CPU and memory requests and limits, volume claims and their total size, Services, and how many of them may be load balancers or use node ports (none by default). |

## What it creates

The namespace (Pod Security `baseline`), a ResourceQuota, a LimitRange, a ConfigMap `team-members`, and, when at least one service is listed,
the Role `team-member` with one RoleBinding for the members. No right outside the namespace, and no ClusterRole.
It creates no NetworkPolicy: whoever wants network rules between namespaces adds them.

## Who is a member

A name is bound only after the platform has given that person a namespace of their own at sign-in (tenant onboarding writes the annotation
`krateo.io/tenant-username` on it), and only while no namespace of theirs is marked `identity.krateo.io/access: none`. Until then the name stands
under `waitingForFirstSignIn` in the ConfigMap `team-members` (or under `accessClosed`, if their access is closed). A name nobody has signed in with is never bound. The person is picked up at a later
reconcile of the team, without an edit.

## What a team still waits for

Beside the team's own record, in the record's namespace, stands a small report (a ConfigMap `<release>-team-report` with the label `krateo.io/composition-report`): how many
people wait for their first sign-in, how many have their access closed, and which services aren't offered. It counts people and never names them. A
platform that shows reports puts it in the record's `status.reports`; on any other it is only a ConfigMap. Nothing depends on it. `status.reports` shows at most
20 entries of a report; the ConfigMap `team-members` holds them all.

## Which blueprints to give

Register the blueprints meant for teams in the namespace `krateo-catalog`; what is registered elsewhere can't be given. If a blueprint leaves it later, its
teams go on without it: they stop creating and changing orders of that kind, and the ConfigMap `team-members` names it under `notOffered`.
If the definition is created again, its teams can read but not order that kind for a short time, until the platform has read it and the team is reconciled.

### Offering a blueprint of your own

A blueprint that the platform's operator rolls out to `krateo-catalog` comes with everything below
([where the blueprints are registered](blueprint-rollout.md#where-the-blueprints-are-registered)). For a blueprint of your own, an administrator of
the platform creates three objects in `krateo-catalog`. The example is for `web-app` 0.1.2 and the group `/child:alpha.dev:tenant`.

1. The CompositionDefinition, with an ordinary sign-in:

   ```yaml
   apiVersion: core.krateo.io/v1alpha1
   kind: CompositionDefinition
   metadata: {name: web-app, namespace: krateo-catalog}
   spec:
     chart: {url: "oci://ghcr.io/krateo-blueprints/charts/web-app", version: 0.1.2}
   ```

2. The Role and the RoleBinding that let the members see it. Changing roles is a critical action, so both need the second sign-in step
   (password and one-time code). The access of that step lasts 15 minutes and goes to the portal's data service, not to a kubeconfig:

   ```yaml
   apiVersion: rbac.authorization.k8s.io/v1
   kind: Role
   metadata: {name: web-app-blueprint-readers, namespace: krateo-catalog}
   rules:
     - {apiGroups: [core.krateo.io], resources: [compositiondefinitions], verbs: [get, list, watch]}
     - {apiGroups: [""], resources: [configmaps], resourceNames: [webapps-v0-1-2-jsonschema-configmap], verbs: [get]}
   ---
   apiVersion: rbac.authorization.k8s.io/v1
   kind: RoleBinding
   metadata: {name: web-app-blueprint-readers, namespace: krateo-catalog}
   roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: web-app-blueprint-readers}
   subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: "/child:alpha.dev:tenant"}]
   ```

   Send each as JSON, with the access token that the second step returned (`POST /oidc/stepup` of the platform's sign-in service):

   ```
   POST https://<the data service>/call?apiVersion=rbac.authorization.k8s.io%2Fv1&resource=roles&namespace=krateo-catalog&name=web-app-blueprint-readers
   Authorization: Bearer <token>
   Content-Type: application/json
   ```

   The same for the RoleBinding, with `resource=rolebindings`.

- **The list can't be limited to one blueprint by name:** the portal reads the list of definitions, and a Role with `resourceNames` shows the members an
  empty page. So every member sees every definition in `krateo-catalog`, and the name of a registry user and of a Secret in it, never the Secret's content.
- At a new version of the blueprint the name of the form's ConfigMap changes: add it to the Role, with the second step again.
- Don't add the blueprint to `components` of the platform's `Installer` object: the next change of the platform's settings would be refused.

Give a team blueprints whose resources all stay inside the order's namespace: those are the ones its quota counts. The blueprint's
`krateo.io/creates` annotation and a render of its chart show what it creates.

A service whose form lets people choose the program lets the team run programs of its own, within its quota and the namespace's Pod Security level. Give it
only to teams that may do that.

Taking a service away stops the members from creating, changing and deleting orders of that kind; they can still read them, and the ConfigMap
names the kind under `noLongerGiven`. What runs keeps running until an administrator deletes it. Deleting the team deletes its namespace and everything in it.

Some services can only be ordered by the platform's administrators: the platform's own kinds, account blueprints, and OpenStack with its components. The form
refuses them, and a team that already has one loses every right on it, reading too. The list is `files/never-offered.yaml` in the chart; no order can change it.
The list also holds general names, such as `redis`, `mariadbs`, `memcacheds` and `rabbitmqs`. These names are reserved for OpenStack's components; a blueprint of your own with the same kind name can't be
given to a team: give it another kind name. The same list holds for the platform key `child-tenancy-compositions` and for the Role `tenant-onboarding` writes.

## Removing a person

Removing a name from `members` removes that person's access to the team. When somebody leaves, do both: end their sign-in and take the name
out of `members`.
