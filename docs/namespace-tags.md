# Namespace tags

People do not patch namespaces. To put a label on a tenant namespace they create a small request, and one program keeps
the labels of the live requests on the namespaces.

## The request

```yaml
apiVersion: governance.krateo.io/v1
kind: NamespaceTagRequest
metadata:
  name: acme.team                  # <namespace>.<key>, the key written as below
  namespace: tag-requests
spec: {namespace: acme, key: team, value: blue}
```

- The label is on the namespace while the request exists. Deleting the request removes exactly that label.
- A request cannot be changed: delete it and make a new one.
- The name is `<namespace>.<key>` with the key escaped so that two different keys can never give one name: `-` is written
  `-0`, `.` is written `-1`, `/` is written `-2`. The key `a.b/c` in namespace `ns` is the request `ns.a-1b-2c`; the key
  `a/b.c` is `ns.a-2b-1c`. So one key in one namespace has one request, and a second request for it cannot exist.

  | Key | Namespace | Name of the request |
  |---|---|---|
  | `team` | `acme` | `acme.team` |
  | `a.b/c` | `ns` | `ns.a-1b-2c` |
  | `a/b.c` | `ns` | `ns.a-2b-1c` |
  | `cost-center` | `acme` | `acme.cost-0center` |
- Keys are lowercase letters, digits, `-`, `.` and at most one `/`, at most 63 characters. Keys that contain
  `kubernetes.io/`, `k8s.io/` or `krateo.io/`, and the tenant label itself, are refused.
- The platform writes the name of the person who created the request into the annotation
  `governance.krateo.io/requested-by`; a value sent by the person is replaced, and it cannot be changed later.
- `status.phase` says `Applied` or `Refused`, with the reason in `status.message` (not a tenant namespace, a reserved key,
  a label somebody else already set with another value).

## What applies it

The namespace tag setter owns, with its own server-side-apply field manager, exactly the labels of the live requests of a
tenant namespace. It never forces: a label somebody else set is never changed or removed by it, and it removes only a
label its own manager owns. Each pass reads all requests and all tenant namespaces completely; if a reading fails or is
incomplete it changes nothing and says so in its log. A request deleted while the program was down is cleaned up on its
first pass after it returns. One pass releases at most `maxReleasesPerPass` labels; more is treated as a fault.

## What limits it

The program's account holds `patch` on namespaces, which RBAC cannot narrow to labels. A native admission rule
(`namespace-tag-setter-guard`) limits exactly that account: it may only update a tenant namespace, may change nothing but
labels, and may not add, change or remove a reserved key or the tenant label. The program does not start acting unless
that rule's binding exists. People hold no right on namespaces; they hold create, get, list, watch and delete on requests
in the request namespace and nothing else (`requesterGroups`).

The chart needs Kubernetes 1.36 or later (native validating and mutating admission policies, `v1`). On an older cluster it
refuses to render, with that text.

## Install

`helm install namespace-tags ./namespace-tags --set image=<image> --set 'requesterGroups={...}'`. The image holds the
`namespace-tag-setter` command. The proof is `namespace-tags/hack/e2e.sh` (kind).
