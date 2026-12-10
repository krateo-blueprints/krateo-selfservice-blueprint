---
type: Runbook
title: Service desk demo runbook (one tenant, in order)
description: The exact order to bring the child service desk up for one tenant - Zendesk setup, the tenant CR edit, the wait, the run-once authorization script, and the first test request.
tags: [service-desk, zendesk, tenant, runbook]
timestamp: 2026-12-10T00:00:00Z
---

# Service desk demo runbook

Five steps, in this order, for one tenant (called `acme` below). Background, the token Secret
contract and what the chart renders are in [service-desk.md](service-desk.md). Steps 1, 2 and 4 are
clicks and one command by a person; the chart and the child installer do the rest.

Rule for the whole runbook: the token belongs to the tenant's support-contact **end user**. Never
authorize as an agent or an admin; the script refuses it.

## 1. Zendesk admin setup (once per tenant)

Zendesk Admin Center, as an admin. Screen names follow Zendesk's current Admin Center; if one has moved,
the field names are what matter.

1. **People > Organizations > Add organization.** Name: `acme` (the instance name, exactly). Save.
2. **People > Users > Add user.** Name: the support contact. Email: the contact's address. Role:
   **End user**. Organization: `acme`. Save. (If the contact already exists, open them, set Role to End
   user and Organization to `acme`.) One contact per tenant: their requests are the only ones the token can see.
3. **Apps and integrations > APIs > Zendesk API.** On the **Settings** tab make sure **Token access**
   is enabled. Then on the **OAuth Clients** tab choose **Add OAuth client** and fill in:
   - Name: `acme service desk` (anything recognizable).
   - Description and Company: free text.
   - Unique identifier: `krateo-acme-public`. This is the **client id**; it is not a secret and goes into the
     tenant CR in step 2.
   - Client kind (or "Kind"): **Public**, with PKCE. There is no client secret for a public client; do
     not create or copy one.
   - Redirect URLs: `http://127.0.0.1:8765/callback` (the script's listener; if you pass another
     `--redirect-port`, register that one).
   Save.

Nothing here is saved by anyone but you.

## 2. The tenant CR edit

On the parent, in the tenant's selfservice composition, set:

```yaml
childKrateo:
  serviceDesk:
    enabled: true
    oauthClientId: krateo-acme-public
```

`tokenRotation` stays at its default (`true`). `oauthClientId` is required while rotation is on: a
refresh must use the same client the token was authorized with.

## 3. Wait for the child installer to create `zendesk-acme`

The child installer creates the namespace `zendesk-acme` in the child once the desk is on and the child
has reconciled. Until then the script refuses (its first check is that namespace). Look in the child:

```sh
kubectl --context <child> get namespace zendesk-acme
```

You need a kube context for the **child**, not the parent. Get it yourself, for example:

```sh
vcluster connect acme -n <namespace of the child> --update-current=false --kube-config ./acme-child.kubeconfig
export KUBECONFIG=./acme-child.kubeconfig
kubectl config current-context        # the value for --child-context below
```

## 4. Authorize (run once)

Open a browser that is signed in to Zendesk as the support contact from step 1 (a private window
signed in as that user, not your own session), then:

```sh
hack/servicedesk-authorize.sh --instance acme --client-id krateo-acme-public --child-context <child-context>
```

It prints an authorize URL: open it in that browser and approve. The browser lands on a short "Done"
page on `127.0.0.1`. (Browser on another machine: add `--paste`, then paste the address the browser ends up
on, or just its `code`.) The script then:

- exchanges the code for a token pair (access 48 hours, refresh 30 days) without printing, saving or
  passing either in an argument list;
- checks, with that token, that its user is an end user and prints only the role and the organization
  name (`requester role: end-user; organization: acme`); if the role is anything else it writes
  nothing, tells you how to revoke, and exits 3;
- creates the Secret `zendesk-request-token` in `zendesk-acme` with the keys `token` and
  `refresh_token` and the label `external-secrets.io/type=webhook`, and checks that shape without reading
  a value.

An existing Secret is refused unless you pass `--replace`. `--verify-only` re-checks the Secret's shape
later. The token lists no request on a fresh tenant, so the role check can only say "cannot be
checked" the first time; step 5 gives it a request, and its requester should be the support contact in the
Zendesk agent UI.

## 5. File one test request

In the child portal, as a user of the configured `requesterGroups`, open **Service desk**, raise a
request (subject, description, type, priority), and look for it in Zendesk under the organization `acme`,
requested by the support contact. A request that was stuck on `ObserveFailed` (HTTP 401) before step 4
leaves that state within the next reconcile:

```sh
kubectl --context <child> get zendeskrequests -A
```

Rotation keeps the token valid from here on. To redo the authorization (refresh token expired, contact
changed), run step 4 again with `--replace`.
