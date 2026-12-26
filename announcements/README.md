# announcements

Platform singleton, installed once on the parent. Platform admins publish **maintenance notices, incident notices and general
communications** as `Announcement` objects; users see the ones that apply to them on the portal home page and on the page of the
service concerned. Published to `oci://ghcr.io/krateo-blueprints/charts/announcements` (private package, not indexed).

The chart ships the CRD, the RBAC, two RESTActions, and (`portal.enabled`, default true) the admin page "Announcements" with its
three RESTActions and its RBAC (see [The admin page](#the-admin-page)). Showing the notices on the home and service pages is the
portal's job (see [What the portal does](#what-the-portal-does)).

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
| `spec.blueprintNamespace` | no | with `blueprint` only: the namespace of that blueprint's CompositionDefinition (a DNS label). Two CompositionDefinitions in different namespaces can share a name; absent means any namespace, so a notice that does not set it shows for every blueprint of that name. **Refused without `blueprint`** (a notice with no blueprint is a home-page notice, so a namespace would silently do nothing); the API server refuses it, the admin form included |
| `spec.titleKey` | no | a translation key for the title, at most 128 characters |
| `spec.titleParams` | no | at most 16 string values (each at most 256), the values for `titleKey` |
| `spec.textKey` | no | a translation key for the text, at most 128 characters |
| `spec.textParams` | no | at most 16 string values (each at most 256), the values for `textKey` |

`title` and `text` stay required: the portal falls back to them when it has no translation. The earlier single pair `spec.key` /
`spec.params` is **removed** (no alias): that is a breaking change to `v1alpha1`, and an Announcement that still sets `key` or
`params` has them pruned by the API server (they are never stored or returned).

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
| `announcements-blueprint` | the same, plus the items of the blueprint whose page it is: `spec.blueprint` equals the extra `name`, and, when the notice sets `blueprintNamespace`, it equals the extra `namespace` | `name`, `namespace` of the blueprint (its CompositionDefinition), as the portal's blueprint page sends them |
| `announcements-service` | the same, plus the items of one blueprint: the extra `blueprint` when given, otherwise the blueprint derived from the composition identified by the extras | `blueprint` (override), or `name`, `namespace`, `apiVersion`, `kind` of the composition |

Which RESTAction belongs to which portal page, set on the page chart's value `announcements.apiRef` (`name`, `namespace`):

| Portal page chart | `announcements.apiRef.name` |
|---|---|
| `dashboard-page` | `announcements-home` |
| `compositions-page` | `announcements-service` |
| `blueprints-page` | `announcements-blueprint` |

The three are readable by name through the Role `krateo-announcements-read`.

**Blueprints that share a name.** A CompositionDefinition is namespaced, so two can share a name. `announcements-blueprint` and
`announcements-service` apply the same rule: a notice with `spec.blueprintNamespace` shows only for that namespace (the page's
`namespace` extra, or the composition's label `krateo.io/composition-definition-namespace`); a notice without it shows for the name in any
namespace. With the plain `blueprint` extra on `announcements-service` the match is on the name only. A composition without the namespace
label, or a call whose `namespace` is missing or invalid, does not match a notice that names a namespace.

Call shape (the extra is matched by string equality in the filter and never put in a path):

```
GET /call?resource=restactions&apiVersion=templates.krateo.io/v1&name=announcements-service&namespace=krateo-system&extras={"blueprint":"shop"}
```

With no blueprint (no usable `blueprint` extra and no composition identity that resolves), `announcements-service` returns what
`announcements-home` does.

### The blueprint derived from a composition

A composition page cannot pass `blueprint` (a nested call gets the outer request's extras), so it calls `announcements-service`
with the composition's identity as extras, `{"name", "namespace", "apiVersion", "kind"}` (and `username`, which is not read), and the
RESTAction derives the blueprint itself:

1. `disc`: `GET /apis/<group>/<version>` (API discovery) to find the plural resource name of `kind`. The plural is read from
   discovery, never guessed from the Kind.
2. `composition`: `GET /apis/<group>/<version>/namespaces/<namespace>/<plural>/<name>`.
3. The blueprint is the value of the label **`krateo.io/composition-definition-name`** on that composition. core-provider's
   composition-dynamic-controller stamps it on every composition it reconciles (with `-namespace`, `-group`, `-version`,
   `-resource`), and it names the CompositionDefinition that owns the composition. A blueprint is a CompositionDefinition, so
   that name is the blueprint name; no second read of the CompositionDefinition is made (a tenant cannot read them).

Both reads are made with **the caller's own token** (no `userAccessFilter`, which would dispatch as snowplow), so a tenant resolves
only a composition it may read. A composition the caller cannot read, one that does not exist, and any failed step all give the same
result, the home list, and the output carries no error text, so existence is not leaked. An explicit `blueprint` extra, when present,
overrides the derived one. Every value that goes into a path is validated first (group and composition name: DNS-1123 subdomain;
namespace and version: DNS-1123 label; kind: identifier; plural: lower-case letters and digits); a value that does not validate
makes no call and gives the home list.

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
     "startsAt": "...", "endsAt": "...", "titleKey": "announcements.welcome.title", "titleParams": {"year": "2026"}, "textKey": "announcements.welcome.text", "textParams": {"year": "2026"}}
  ]
}
```

`blueprint` is present only on `service` items, `titleKey`, `titleParams`, `textKey` and `textParams` only when set.

**The order is a guaranteed contract.** Items are sorted severity (`error`, then `warning`, then `info`), then `startsAt`, then namespace, then name, and the list is cut at `maxItems` after sorting; the same input gives the same bytes. The portal takes the first N items as returned and never sorts client-side. A failed read gives `{"count": 0, "items": []}`
with the error under `announcementsError`; it never breaks the page that embeds it. The result changes with time (an item appears
at `startsAt` and goes at `endsAt`), so the portal should re-read it, not cache it for long.

## What the portal does

The portal references the two RESTActions through its own values key `announcements.apiRef: {name, namespace}` (name
`announcements-home`, `announcements-service` or `announcements-blueprint`, see the table above; namespace `krateo-system` unless `platformNamespace` is changed). The portal
renders the items (severity as the alert style, `title`, `text`, or its own translation for `titleKey`/`titleParams` and `textKey`/`textParams`, falling back to `title` and `text`) and passes the
`blueprint` extra on a service page.

## The admin page

Behind `portal.enabled` (default `true`), the chart renders a portal page **Announcements** (`/announcements`, menu group
Administration) so that platform admins publish, edit and withdraw notices without `kubectl`.

| Object | Kind | What |
|---|---|---|
| `page-announcements` | Flex | the page, with the `krateo.io/nav-*` annotations that make its menu entry |
| `announcements-header` | PageHeader | title and subtitle |
| `announcements-new` | Button | opens the create Form in a drawer |
| `announcements-table` | Table | every announcement: severity, title, scope, namespace, blueprint, startsAt, endsAt, active now; row actions **Edit** (drawer) and **Withdraw** (confirmed DELETE) |
| `announcements-create-form` | Form | severity, title, text, startsAt, endsAt, scope (the whole platform or one tenant), the tenant namespace (listed only for the tenant scope), optional blueprint |
| `announcements-edit-form` | Form | the same fields, pre-filled, submitted as a merge-patch of `spec` |
| `announcements-admin-list`, `-form`, `-edit` | RESTAction | the rows, the create form's schema and namespace list, and the one object to edit |

Shapes, and what each mirrors in krateo-platformops: the page Flex and its menu annotations (showback's admin page and the portal page
charts), the create Form (the portal's `alerts-page` `form.alert-create`: a picker over the namespaces the caller may create in,
`userAccessFilter` with `verb: create`; the picked namespace written to `metadata.namespace` by `payloadToOverride`; the POST goes
through snowplow `/call`, whose target namespace is taken from the body), the edit Form (`form.alert-edit`: a merge-patch to the
target the RESTAction returns), and the Table row actions (the frontend's `Table.example.yaml`: openDrawer with `extras`, and a rest
action whose `target` is built from the row, here `DELETE` on `announcements/${namespace}/${name}`).

- **Scope** is chosen in the form: platform writes to `platformNamespace`; tenant writes to the namespace picked from the list
  (namespaces labelled `krateo.io/tenant=true` where the caller may create an Announcement). The blueprint is optional and narrows either.
  The tenant namespace is **required** and has **no preset** (nobody is offered a customer by default): the form shows it directly
  below Scope, and only while the scope is "One tenant". The blueprint and its namespace stay under "Advanced".
- **Times** are not preset. A RESTAction's answer is cached by snowplow with `now` frozen, so a time computed in it is the time of
  the cache fill, not of the person opening the form, and the frontend's `{now}` token is applied only to a literal override value
  (it would not survive the form's whole-`spec` override, and cannot give "an hour later"). Both fields say how to write one, with an example.
- **Translations.** Every visible text of the page and of both forms has a catalog key (`app.announcements.*`) beside its English
  literal, so the portal shows it in the person's language and falls back to the literal where the frontend catalog has no entry.
  `tests/translation-keys.txt` is the list of keys the chart uses (`tests/filters.sh` keeps it equal to the render); the English and
  Italian texts live in the frontend's catalog. The menu entry and the header title carry their key only while `portal.nav.label` is
  the default, so a label an installation changed is shown as written.
- **Withdraw** deletes the object, after a confirmation. **Edit** cannot change the name or namespace (a different scope means a new
  announcement); an emptied blueprint is sent as `null`, which removes the field.
- **Who sees it.** The page objects live in the page namespace (`portal.namespace`, default `platformNamespace`) and a namespaced Role
  `krateo-announcements-page-reader` lets `portal.adminGroups` (default `adminGroups`) `list` flexes (the sidebar's discovery) and `get`
  the page's widgets and RESTActions **by name**. Nobody else holds it: no tenant, not `system:authenticated`, and `system:*` and `*`
  are refused at render. The sidebar lists only the page roots a person may `list`, so a tenant has no menu entry and a deep link meets
  the portal's denied state. The writes are the admin ClusterRole's, unchanged.
- **Needs** frontend and frontend-crds 1.8.218 or later (the rest-action `target` needs 1.8.214; the Form `optionLabels` is in the published CRDs from 1.8.218), recorded in `Chart.yaml`.

Not proven on a cluster with the real portal by this repository's tests: how the widgets render and that snowplow takes the POST
namespace from `metadata.namespace` (the same assumption `form.alert-create` already relies on). The kind test proves the RBAC; the
unit tests prove the rendered shapes.

## Values

| Key | Default | |
|---|---|---|
| `platformNamespace` | `krateo-system` | namespace of platform-wide notices, of the RESTActions and of the platform Role |
| `readerGroups` | `[system:authenticated]` | who reads the platform namespace |
| `adminGroups` | `[admins]` | who writes everywhere |
| `tenantCapability.aggregateTo` | `[tenant-reader]` | aggregating roles the tenant read ClusterRole joins |
| `maxItems` | `50` | most items one RESTAction returns |
| `portal.enabled` | `true` | render the admin page, its RESTActions and RBAC |
| `portal.namespace` | `""` | namespace of the page objects; empty means `platformNamespace` |
| `portal.adminGroups` | `[]` | who may open the page; empty means `adminGroups` |
| `portal.nav` | Administration, `/announcements`, order 40 | the menu entry |

## Installing

Removing the chart keeps the `Announcement` definition and every announcement (`helm.sh/resource-policy: keep`);
installing it again under the same release name takes them over. To remove them, delete the CustomResourceDefinition.
To install it with Helm under another release name, first hand the definition over to that release:
`kubectl annotate crd announcements.selfservice.krateo.io meta.helm.sh/release-name=<release> meta.helm.sh/release-namespace=<namespace> --overwrite`

Install once on the parent, in `platformNamespace`. The CRD is a template, so a chart upgrade updates the schema. The RESTActions'
read needs snowplow's own account to list Announcements cluster-wide, as `child-platform-status` already relies on for its
`userAccessFilter` reads (snowplow 1.12.x or later).

## Tests

- `helm unittest announcements`: the CRD, the RBAC, the RESTActions and the admin page (widgets, RESTActions, Role and binding).
- `tests/filters.sh`: both RESTActions' jq, extracted from the render, against lists built from the current time (active window,
  scope, blueprint selection, order, bound, unreadable times), and the blueprint derivation (the iterators, the label, the override,
  malformed extras), then the create form's schema (the tenant namespace is required with no preset, no preset times, every field
  has its keys, each with a planted fault that must be caught) and the translation key list.
- `hack/kind-live.sh` (workflow `announcements-kind`): on kind, the CRD's refusals (endsAt before startsAt, empty and blank title,
  bad severity and others), what alice, bob, carol and an admin may read and write (impersonated), the home list built from real
  objects, and two planted controls that remove the namespace restriction and must make the cross-tenant check fail.
  Section 6 adds the admin page: an admin holds every page grant, a tenant and a plain signed-in user get 403 on the widgets and the
  RESTActions, and a planted control makes the page readable by `system:authenticated`, which must make the tenant check fail.
  `krateo-capability-roles` is not installed there; its aggregating role and per-namespace RoleBinding are created by hand, said so
  in the script.
