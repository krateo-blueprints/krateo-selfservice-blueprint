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
| `childKrateo.serviceDesk.platform.*` | platform only | Zendesk base URL, the queue field id, the namespace prefix and the Secret name. Refused at admission when a CR sets it. |

`platform.queueFieldId` is 0 (no queue) until the child installer accepts
`componentValues.zendesk-kog.restDefinitions.request.queue`; a key the installer's schema does not
declare fails the child's render.

## The token Secret

The chart creates **no Secret and holds no token**. It only names one:

- namespace `zendesk-<instanceName>`, name `zendesk-request-token`;
- keys `token` (the access token) and `refresh_token`;
- label `external-secrets.io/type=webhook` (External Secrets Operator refuses to read the Secret
  without it).

Until that Secret exists, a request stays `Ready=Unknown` (`ObserveFailed`, HTTP 401) and the portal
says the desk is unreachable. Once it exists, rotation keeps it valid: it refreshes every 24 hours,
asks for 48-hour access tokens and 30-day refresh tokens, and merges into the Secret, which it never
deletes.

## What the tenant sees

A "Service desk" page in the child portal for the configured groups: the requests the person may
list in the organisation's namespace, a form to raise one (subject, description, bug or feature
request, priority), and each request's state as the provider reports it.
Nothing is shown about Krateo's Zendesk itself, and there is no link into it.
