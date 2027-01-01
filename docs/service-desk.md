---
type: Decision
title: Service desk in the child (support requests to Krateo's Zendesk)
description: How a child Krateo files support requests from its own portal into Krateo's Zendesk as the tenant's own support contact, what childKrateo.serviceDesk renders into the child installer, the token Secret contract, and what this chart deliberately does not do. Off by default.
tags: [service-desk, zendesk, tenant, external-secrets, child]
timestamp: 2026-12-09T00:00:00Z
---

# Service desk in the child

A tenant's child portal can raise support requests that land in Krateo's Zendesk. The request is a
`ZendeskRequest` custom resource in the child; the child's `zendesk-kog` provider files it through
the Zendesk **Requests API** with an **end-user** OAuth token, so the token can see only that
customer's own requests. No admin, agent, API or client-credentials token is ever in a child, and
deleting a request never calls Zendesk.

Off by default. With `childKrateo.serviceDesk.enabled` false the child installer values are
byte-identical to a render without this feature.

## What the chart renders

With `enabled: true` the child installer gets:

- `features.serviceDesk: true` (installs `service-desk-page`, `zendesk-kog`, `zendesk-organisations`
  and the External Secrets Operator the rotation needs);
- `componentValues.zendesk-kog.zendesk.baseUrl`;
- `componentValues.zendesk-organisations` with **one** organisation: name = the instance name,
  namespace `zendesk-<instanceName>` (created, kept on uninstall), `tokenSecretRef` naming the Secret
  below, `requesterGroups`, `tokenRotation` and `oauthClientId`;
- `componentValues.service-desk-page.readerGroups`, the same groups, so they see the page.

| field | who | meaning |
|---|---|---|
| `childKrateo.serviceDesk.enabled` | tenant or admin | default `false` |
| `childKrateo.serviceDesk.oauthClientId` | admin | the public OAuth client the support contact's token was authorized with (one per customer). Required while rotation is on. Not a secret. |
| `childKrateo.serviceDesk.tokenRotation` | tenant or admin | default `true`: External Secrets Operator rotates the token in the child. |
| `childKrateo.serviceDesk.requesterGroups` | tenant or admin | child groups that use the desk. Empty (what a portal form submits) means `admins`, plus the instance's parent-SSO group when parent SSO is on. |
| `childKrateo.serviceDesk.conversation` | tenant or admin | default `true`: read a request's public comments (kind `ZendeskRequestConversation`). |
| `childKrateo.serviceDesk.reply` | tenant or admin | default `true`: add a public comment to a request (kind `ZendeskRequestReply`). |
| `childKrateo.serviceDesk.history` | tenant or admin | default `true`: read a request's status and created / last-update / resolved times (kind `ZendeskRequestHistory`, read-only). |
| `childKrateo.serviceDesk.list` | tenant or admin | default `false`: one read-only list of every request of the customer's organization (kind `ZendeskRequestOverview`). See [below](#the-list-of-all-requests-optional-off-by-default). |
| `childKrateo.serviceDesk.verifyRequest.id` | platform administrator | default empty: a Zendesk request id; renders the one-shot verification Job below. |
| `childKrateo.serviceDesk.platform.*` | platform only | Zendesk base URL, the queue field id, the namespace prefix and the Secret name. Refused at admission when a CR sets it. `platform.baseUrl` has no default: set it in the ChildPlatformProfile (`spec.childKrateo.serviceDesk.platform.baseUrl`, for example `https://example.zendesk.com`); a SelfserviceKrateo that turns the desk on while it is empty is refused at render, naming the key. |

`platform.queueFieldId` is 0 (no queue) until the child installer accepts
`componentValues.zendesk-kog.restDefinitions.request.queue`; a key the installer's schema does not
declare fails the child's render.

## The token Secret

The chart creates **no Secret and holds no token**. It only names one:

- namespace `zendesk-<instanceName>`, name `zendesk-request-token`;
- keys `token` (the access token) and `refresh_token`;
- label `external-secrets.io/type=webhook` (External Secrets Operator refuses to read the Secret
  without it).

The one-time authorization that creates it is `hack/servicedesk-authorize.sh`; the order of the whole
bring-up is in [service-desk-demo-runbook.md](service-desk-demo-runbook.md).

Until that Secret exists, a request stays `Ready=Unknown` (`ObserveFailed`, HTTP 401) and the portal
says the desk is unreachable. Once it exists, rotation keeps it valid: it refreshes every 24 hours,
asks for 48-hour access tokens and 30-day refresh tokens, and merges into the Secret, which it never
deletes.

## What the tenant sees

A "Service desk" page in the child portal for the configured groups: the requests the person may
list in the organisation's namespace, a form to raise one (subject, description, bug or feature
request, priority), and each request's state as the provider reports it.
Nothing is shown about Krateo's Zendesk itself, and there is no link into it.

## External Secrets Operator in a federated child

A child with SSO federation already runs External Secrets Operator: this chart installs it as the
init-helm release `external-secrets` in `krateo-system` (`childKrateo.operators.eso`). The desk's
`features.serviceDesk` makes the child installer install its own `external-secrets` component, which
the composition controller names `external-secrets` in `krateo-system`: the same release. The
controller upgrades a release that exists, so the two never collide; what they share is one release
with two writers. If the writers install different versions, every re-apply (vcluster re-runs its
init-helm entries when the spec changes) swaps ESO between them.

So the chart's entry is the installer's pin: the same chart, source and version
(`oci://ghcr.io/external-secrets/charts` `external-secrets` 2.14.0 at child installer 0.3.784), with no
values, as the installer passes none. `hack/check-child-installer-schema.sh` fails the build when the
chart's entry differs from the external-secrets pin in the child installer version the chart pins, or
when that installer starts passing values for it; move the two together.

Everything a federated child installs uses only these ESO APIs, audited over the 93 charts the child
installer pins, `child-sso-federation` and `child-sso-identity`: `ExternalSecret` and `SecretStore` at
`external-secrets.io/v1`, `Webhook` and `Password` at `generators.external-secrets.io/v1alpha1`. ESO 2.14
serves all four (nothing uses `v1beta1`, which 2.14 does not serve by default).

`hack/kind-service-desk-eso.sh` (workflow `service-desk-eso-kind`) proves it on kind: an existing child
on ESO 0.19.2 is upgraded to 2.14.0 by the chart's entry; the installer's upgrade of the same release
then renders exactly the same manifests; the entry applied again changes nothing; and the token rotation
(a Webhook generator and an `ExternalSecret` against an in-cluster mock of the Zendesk token endpoint,
which accepts only the refresh token the previous call returned) works after every step.

## Conversation and reply (optional, off by default)

`zendesk-kog` 0.4.0 adds two kinds that run as the same end user, with the same token Secret as `ZendeskRequest`:
`ZendeskRequestConversation` (read a request's public comments, oldest first, into `status`) and
`ZendeskRequestReply` (add one public comment, sent once per `spec.reference`). With the desk on, a tenant turns
them on per instance:

```yaml
childKrateo:
  serviceDesk:
    enabled: true
    oauthClientId: <client id>
    conversation: true
    reply: true
```

That renders, in the child installer values, `componentValues.zendesk-kog.restDefinitions.conversation.enabled` and
`.reply.enabled`, and `conversation: true` / `reply: true` on the one organisation, so `zendesk-organisations`
renders a `ZendeskRequestConversationConfiguration` and a `ZendeskRequestReplyConfiguration` naming the same token
Secret and adds the kinds' rules to the organisation's Role for `requesterGroups`: the existing authorization path,
no second one. Both default to `true` (with `enabled`); set `false` to keep the desk to filing requests, and then the render has neither key.

**The pin is the installer's.** This chart pins no `zendesk-kog` version: the child installer does
(`childKrateo.installer.version`, 0.3.5 at installer 0.3.860) and its values schema is closed, so a child installer
that still pins `zendesk-kog` 0.3.x refuses these keys and the child's render fails. The default installer does; `conversation` or
`reply` need a child installer that pins `zendesk-kog` 0.4.0 or later and declares the keys;
`hack/check-child-installer-schema.sh` renders the shape and skips it, saying so, until the pinned installer does.

### Verification Job

With `conversation`, `reply` and `verifyRequest.id` set (the id of an existing request, its `ZendeskRequest`
`status.id`), the chart adds a one-shot Job `zendesk-verify-<id>` to the child's `krateo-system`. It works through the
child's Kubernetes API only, creating and reading `ZendeskRequestConversation` and `ZendeskRequestReply` objects in the
organisation's namespace; the kinds' controllers read the token Secret, the Job does not mount, read or create any Secret.
Its ClusterRole (the namespace does not exist when the init manifests apply) is bound to the Job's ServiceAccount
only. It logs `PASS` / `FAIL` lines and exits 1 on any `FAIL`:

- kinds and Configurations present;
- the conversation reads, oldest first, no repeated comment, `comment_count` covers the comments returned;
- the first comment carries the line `[krateo-ref: <reference>]` of the request's `spec.krateo_reference`;
- a reply with the fixed reference `verify-<id>` is sent, read back once, and sent again after deleting and recreating
  the object: still once (no duplicate send). Re-running the Job for the same id adds no second comment.

## The list of all requests (optional, off by default)

`childKrateo.serviceDesk.list: true` gives the customer's administrators one read-only list of all requests of their organization, also
those that were not raised in the portal (kind `ZendeskRequestOverview`, `zendesk-kog` and `zendesk-organisations` 0.6.0). It needs two
things from the platform's operator, and the render stops with a message when one is missing:

- the organization of this platform, in the `ChildPlatformProfile` named `default`. An entry is for the platform of that namespace
  and cluster name; two entries for one platform are refused. An order cannot carry the number.

  ```yaml
  spec:
    childKrateo:
      serviceDesk:
        platform:
          organizations:
            - namespace: tenant-example
              name: example
              organizationId: 7001
  ```

- a child installer that accepts the list's settings.

The support contact needs the right to see the requests of its whole organization at the service desk; without it the list holds only the
contact's own requests. The readers are the customer's administrators (the platform key `admin-groups` and, with parent sign-in, the
instance's groups), whatever `requesterGroups` says.

## Request history (optional, off by default)

`zendesk-kog` 0.5.0 adds a third optional kind, `ZendeskRequestHistory`: read-only, one object per request, whose
`status` mirrors the request's current status and its created, last-update and resolved times and the resolution
time. It is read as the same end user, with the same token Secret, and writes nothing to the ticketing system. With
the desk on, a tenant turns it on per instance:

```yaml
childKrateo:
  serviceDesk:
    enabled: true
    oauthClientId: <client id>
    history: true
```

That renders `componentValues.zendesk-kog.restDefinitions.history.enabled` in the child installer values and
`history: true` on the one organisation, so `zendesk-organisations` renders a `ZendeskRequestHistoryConfiguration`
naming the same token Secret and adds `zendeskrequesthistories` (get, list, watch, create) and its Configuration
kind to the organisation's Role for `requesterGroups`: the existing authorization path, no second one. It defaults
to `true` (with `enabled`); set `false` and the render has neither key. It is independent of `conversation` and `reply`.

**It needs a child installer release that pins both `zendesk-kog` and `zendesk-organisations` at 0.5.0 or later** (such a
release also declares `restDefinitions.history` and `organisations[].history`). On an older installer the keys are
refused by `zendesk-organisations` (its item schema is closed: "additional properties 'history' not allowed"), which
would fail the child's installer composition, while `zendesk-kog` alone would silently ignore
`restDefinitions.history.enabled`. So the chart refuses the option at render, with a message naming the minimum, when
`childKrateo.installer.version` is older than that release; a tenant cannot reach the broken state.
`hack/check-child-installer-schema.sh` renders the shape and skips it, saying so, until the pinned installer declares
the keys.

With `verifyRequest.id` set and `history` on, the verification Job also reads the request's history object and checks
that its status and created time are present (read-only; it adds the kind's read rules to the Job's ClusterRole and
nothing on Secrets). With `history` off the Job is unchanged.
