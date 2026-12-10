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
   - Redirect URLs: **`http://127.0.0.1:8765/callback` must be on the client's redirect URLs.** It is the
     script's local listener; if you pass another `--redirect-port`, register that one instead.
   - Allowed scopes: `requests:read`, `requests:write` **and `users:read`**. This is a precondition: the
     script reads the token's own user (`/api/v2/users/me`) to prove it is an end user of the right
     organization, which needs `users:read`. If the client does not allow it, Zendesk answers
     `invalid_scope` and the script stops, naming this step, before anything is written.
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
has reconciled. Until then the script refuses (its first check is that namespace). To look, run any
command inside the child the same way step 4 does:

```sh
vcluster connect acme -n <namespace of the child> -- kubectl get namespace zendesk-acme
```

`vcluster connect <name> -n <ns> -- <command>` (the `--` command mode, in the CLI since before 0.28 and
documented for 0.38) gives that one command a kubeconfig for the child and nothing is left on disk
afterwards. Do not write the child's kubeconfig to a file.

## 4. Authorize (run once)

Open a browser that is signed in to Zendesk as the support contact from step 1 (a private window
signed in as that user only, never your own admin or agent session), then run the script inside the child:

```sh
vcluster connect acme -n <namespace of the child> -- \
  hack/servicedesk-authorize.sh --instance acme --client-id krateo-acme-public
```

The script writes to the current context of the kubeconfig the command gets. It prints that context and
the API server and asks `[y/N]` before doing anything else (`--yes` skips the question; `--child-context`
names a context you already have instead). Then it prints an authorize URL: open it in that browser and
approve. The browser lands on a short "Done" page on `127.0.0.1`. (Browser on another machine: add
`--paste`, then paste the address the browser ends up on, or just its `code`.) The script then:

- exchanges the code for a token pair (access 48 hours, refresh 30 days) without printing, saving or
  passing either in an argument list;
- reads `GET /api/v2/users/me` with that token and **refuses, writing nothing and exiting 3, unless the
  role is `end-user` and the organization is `acme`** (`--organization` for a different name; default
  is the instance name). It prints only the role and the organization name. If the role or organization
  cannot be determined it refuses as well, and either way it tells you how to revoke the grant. This
  check is mandatory, so a browser that was already signed in as an agent or admin is caught;
- creates the Secret `zendesk-request-token` in `zendesk-acme` with the keys `token` and
  `refresh_token` and the label `external-secrets.io/type=webhook`, and checks that shape without reading
  a value.

An existing Secret is refused unless you pass `--replace`. `--verify-only` re-checks the Secret's shape
later. The refresh in the child's rotation sends no scope, so the refreshed tokens carry the scopes the
first authorization granted.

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
