---
type: Decision
title: The owner's membership is bound to the account's id
description: How a tenant's owner membership in the platform's identity provider is bound to the account's id recorded on the tenant namespace, the three stages of parent-sso-membership-by-id, the order in which a platform moves through them, and how each step is checked without anybody signing in.
tags: [parent-sso, membership, identity-lifecycle, tenant-onboarding, runbook]
timestamp: 2026-12-23T00:00:00Z
---

# The owner's membership is bound to the account's id

## What it is

The owner of a tenant namespace `tenant-<owner>` is added to the group `child:<owner>.<instance>:member` by an identity-lifecycle
`GroupMembership` that this chart writes next to the child's Keycloak client (`templates/parent-sso.yaml`,
`selfservice-krateo.ownerMembership`). The membership can be bound to the account's id instead of a name:

1. tenant-onboarding records the account's issuer and id on the namespace (`krateo.io/tenant-account-issuer`,
   `krateo.io/tenant-account-id`, docs/tenant-onboarding.md). Only Kyverno's background controller may write them.
2. The platform key `parent-sso-membership-by-id` (docs/configuration.md) says what the chart writes from them.

## The three stages, and the order a platform moves through them

| Stage | The chart writes | Needs |
|---|---|---|
| `off` (default) | what it wrote before: `<name>-member` with `spec.username`. A NEW owner gets `spec.expectedUserId` as well, from the namespace's id, `spec.username` from the namespace's `krateo.io/tenant-username` when it holds a usable name, and no `identity.krateo.io/user` label (the controller sets it). | identity-lifecycle 0.22.0 or later, keycloak-config-kog 0.30.0 or later (the CRD must declare `expectedUserId`; an older one stops the render) |
| `add` | `<name>-member-id` with `spec.accountId`, next to the old `<name>-member` while it exists | a version of identity-lifecycle and of keycloak-config-kog that declare `spec.accountId` |
| `switch` | only `<name>-member-id`. The old one is dropped once the new one is read as `Member` with the same id. | the same, and identity-lifecycle keeping the person in the group while an old object goes and another declares the same membership |

In every stage no membership is written while the namespace carries `identity.krateo.io/access: none`.

The same holds once it carries the annotation `krateo.io/tenant-retired`: the owner's account was deleted. The owner's memberships of this platform
are removed at its next render, the platform itself stays as it is, and `status.ownerMembership` of the instance says so. An administrator
then adds somebody on the groups page.

The order, and nothing in between:

1. **The change goes in with `parent-sso-membership-by-id` `off`.** With `off` the render of an owner that has a membership is
   byte-identical to the release before, whether or not the namespace carries the marks (`hack/check-owner-membership-off-identical.sh`,
   with a planted control that fails when the comparison proves nothing). What changes on the platform is the marks on the namespaces.
2. **`add` comes after the platform's sign-in and access checks have passed.**
3. `switch` after `add` has shown, for every owner, the new object `Member` next to the old one.

A stage that cannot be honoured stops the render with a message (and removes nothing): the membership kind served here does not declare
the field the stage writes; the namespace or the existing membership cannot be read on an upgrade; the id on the namespace differs
from the one an existing membership is bound to (a change of owner is a separate procedure, an upgrade never switches the owner).

## Checking a step without anybody signing in

For each owner, read-only:

- the namespace carries both marks and no `krateo.io/tenant-account-conflict`;
- `kubectl -n tenant-<owner> get groupmemberships.identity.krateo.io`: in `add` two objects, both `Member`; in `switch` one, `Member`,
  and `status.userId` equals the id on the namespace;
- the members of the group before and after are the same list;
- no leave event for the owner in the identity provider's admin events between the two objects.

If the old object is already gone and the new one is not `Member` yet, the old one is not recreated: the new object carries the
annotation `krateo.io/owner-membership-note` and the state is reported.
