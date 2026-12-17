# announcements

Platform singleton, installed once on the parent. Platform admins publish **maintenance notices, incident notices and general
communications** as `Announcement` objects; users see the ones that apply to them on the portal home page and on the page of the
service concerned. Published to `oci://ghcr.io/krateo-blueprints/charts/announcements` (private package, not indexed).

The chart ships the CRD, the RBAC, and two RESTActions. It ships no portal page: showing the notices is the portal's job (see
[What the portal does](#what-the-portal-does)).

## Scope

The scope of an Announcement is **where it lives**, plus one optional field:

| Where | `spec.blueprint` | Scope | Shown |
|---|---|---|---|
| the platform namespace (`platformNamespace`, default `krateo-system`) | unset | `platform` | home page of everyone |
| a tenant namespace (`tenant-<name>`) | unset | `tenant` | home page of that tenant only |
| either | a blueprint name | `service` | the page of that blueprint only (platform: for everyone, tenant namespace: for that tenant) |

A service-scoped notice is not shown on the home page.

## The `Announcement` kind

`announcements.selfservice.krateo.io`, version `v1alpha1`, **namespaced**, structural schema, no defaults, no `patternProperties`.

| Field | Required | Rule |
|---|---|---|
| `spec.severity` | yes | `info`, `warning` or `error` |
| `spec.title` | yes | 1 to 200 characters, not blank |
| `spec.text` | yes | at most 4000 characters |
| `spec.startsAt` | yes | RFC 3339 in UTC with a trailing `Z` (`2026-12-20T22:00:00Z`; fractional seconds allowed) |
| `spec.endsAt` | yes | same format; CEL rule `timestamp(self.endsAt) > timestamp(self.startsAt)` ("endsAt must be after startsAt") |
| `spec.blueprint` | no | a blueprint name (lower-case DNS-style, at most 253) |
| `spec.key` | no | a translation key, at most 128 characters |
| `spec.params` | no | at most 16 string values (each at most 256), the values for `key` |

`spec.blueprint` is selected by the RESTAction on the field itself; no label is needed or written.

```yaml
apiVersion: selfservice.krateo.io/v1alpha1
kind: Announcement
metadata:
  name: db-maintenance
  namespace: krateo-system
spec:
  severity: warning
  title: Planned maintenance
  text: The shop database is read-only from 22:00 to 22:30 UTC.
  startsAt: "2026-12-20T20:00:00Z"
  endsAt: "2026-12-20T22:30:00Z"
  blueprint: shop
```

## Who may do what

| Who | What | How |
|---|---|---|
| every group in `readerGroups` (default `system:authenticated`: every signed-in user, tenants included) | get, list, watch Announcements in the platform namespace; get the two RESTActions | `Role` and `RoleBinding` in the platform namespace |
| a tenant | get, list, watch Announcements in **its own namespace only** | ClusterRole `krateo-announcements-tenant-read`, **never bound by this chart**: it joins the tenant reader (`rbac.krateo.io/aggregate-to-tenant-reader`, the `tenant-access` convention), and the tenant holds it through the namespaced RoleBinding `krateo-capability-roles` generates in its namespace |
| `adminGroups` (default `admins`) | create, update, patch, delete (and read) in the platform namespace and in every tenant namespace | ClusterRole `krateo-announcements-admin` and one ClusterRoleBinding |

No ClusterRole is bound to a tenant, no tenant holds a cluster-scoped grant, and nothing here reads a Secret. Group names come
from values only. `tenantCapability.aggregateTo: []` renders no tenant ClusterRole.

## The RESTActions

Both live in the platform namespace and are called through snowplow `/call` as the signed-in user. Each makes one read of every
Announcement (as snowplow's own account) and keeps only the items **the caller may `get` in the item's namespace**
(`userAccessFilter`), so a tenant gets the platform's and its own, an admin gets all, and nobody is told a tenant name. Then it
keeps only the items **active now** (`startsAt <= now < endsAt`; an object whose times cannot be read is dropped) and returns them
sorted `error`, `warning`, `info`, then by `startsAt`, namespace and name, cut at `maxItems` (default 50) after sorting.

| RESTAction | Returns | Request extra |
|---|---|---|
| `announcements-home` | items with no `blueprint`: platform plus the caller's tenant's | none |
| `announcements-service` | the same, plus the items whose `blueprint` equals the extra | `blueprint`: the blueprint name |

Call shape (the extra is matched by string equality in the filter and never put in a path):

```
GET /call?resource=restactions&apiVersion=templates.krateo.io/v1&name=announcements-service&namespace=krateo-system&extras={"blueprint":"shop"}
```

With no (or an empty or non-string) `blueprint`, `announcements-service` returns what `announcements-home` does.

Result:

```json
{
  "count": 2,
  "items": [
    {
      "name": "db-maintenance",
      "namespace": "krateo-system",
      "scope": "service",
      "severity": "warning",
      "title": "Planned maintenance",
      "text": "The shop database is read-only from 22:00 to 22:30 UTC.",
      "startsAt": "2026-12-20T20:00:00Z",
      "endsAt": "2026-12-20T22:30:00Z",
      "blueprint": "shop"
    },
    {"name": "welcome", "namespace": "krateo-system", "scope": "platform", "severity": "info", "title": "...", "text": "...",
     "startsAt": "...", "endsAt": "...", "key": "announcements.welcome", "params": {"year": "2026"}}
  ]
}
```

`blueprint` is present only on `service` items, `key` and `params` only when set. A failed read gives `{"count": 0, "items": []}`
with the error under `announcementsError`; it never breaks the page that embeds it. The result changes with time (an item appears
at `startsAt` and goes at `endsAt`), so the portal should re-read it, not cache it for long.

## What the portal does

The portal references the two RESTActions through its own values key `announcements.apiRef: {name, namespace}` (name
`announcements-home` or `announcements-service`, namespace `krateo-system` unless `platformNamespace` is changed). The portal
renders the items (severity as the alert style, `title`, `text`, or its own translation for `key` with `params`) and passes the
`blueprint` extra on a service page.

**Left for the portal: the admin page.** There is no publishing form here. This repository ships no Form widget or write action to
mirror, and the page needs portal-side support (a Form whose action creates an `Announcement` in the namespace the admin chooses,
and a page and menu entry for it). Until then an admin publishes with `kubectl apply` or any client that can create the kind.

## Values

| Key | Default | |
|---|---|---|
| `platformNamespace` | `krateo-system` | namespace of platform-wide notices, of the RESTActions and of the platform Role |
| `readerGroups` | `[system:authenticated]` | who reads the platform namespace |
| `adminGroups` | `[admins]` | who writes everywhere |
| `tenantCapability.aggregateTo` | `[tenant-reader]` | aggregating roles the tenant read ClusterRole joins |
| `maxItems` | `50` | most items one RESTAction returns |

## Installing

Install once on the parent, in `platformNamespace`. The CRD is a template, so a chart upgrade updates the schema. The RESTActions'
read needs snowplow's own account to list Announcements cluster-wide, as `child-platform-status` already relies on for its
`userAccessFilter` reads (snowplow 1.12.x or later).

## Tests

- `helm unittest announcements`: the CRD, the RBAC and the RESTActions.
- `tests/filters.sh`: both RESTActions' jq, extracted from the render, against lists built from the current time (active window,
  scope, blueprint selection, order, bound, unreadable times).
- `hack/kind-live.sh` (workflow `announcements-kind`): on kind, the CRD's refusals (endsAt before startsAt, empty and blank title,
  bad severity and others), what alice, bob, carol and an admin may read and write (impersonated), the home list built from real
  objects, and two planted controls that remove the namespace restriction and must make the cross-tenant check fail.
  `krateo-capability-roles` is not installed there; its aggregating role and per-namespace RoleBinding are created by hand, said so
  in the script.
