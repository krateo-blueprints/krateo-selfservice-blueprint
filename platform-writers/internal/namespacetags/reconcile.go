package namespacetags

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
)

// Reader gives COMPLETE readings. A reading that is not complete (an error on any page, a page not followed to its
// end) must come back as an error: the reconciler does nothing on an error, so an empty answer produced by a failure
// can never release labels.
type Reader interface {
	ListRequests(ctx context.Context) ([]Request, error)
	ListTenantNamespaces(ctx context.Context) (map[string]Namespace, error)
}

// Writer changes the cluster.
type Writer interface {
	// ApplyLabels applies exactly labels as the labels this manager owns on the namespace (server-side apply,
	// no force). ConflictKeys is set when another writer owns a key with another value: nothing was applied.
	ApplyLabels(ctx context.Context, namespace string, labels map[string]string) (ConflictKeys []string, err error)
	SetStatus(ctx context.Context, request, phase, message string) error
}

// Reconciler runs one pass at a time.
type Reconciler struct {
	R           Reader
	W           Writer
	Reserved    []string
	TenantLabel string
	MaxReleases int
	// Report is called with one line for anything the operator should see (nil = discard).
	Report func(string)
}

func (c *Reconciler) report(f string, a ...any) {
	if c.Report != nil {
		c.Report(fmt.Sprintf(f, a...))
	}
}

// Pass reads, plans, applies. It returns an error when the reading failed (nothing was changed) or when an apply failed.
func (c *Reconciler) Pass(ctx context.Context) error {
	reqs, err := c.R.ListRequests(ctx)
	if err != nil {
		c.report("not acting: the list of requests could not be read completely: %v", err)
		return fmt.Errorf("list requests: %w", err)
	}
	tenants, err := c.R.ListTenantNamespaces(ctx)
	if err != nil {
		c.report("not acting: the list of tenant namespaces could not be read completely: %v", err)
		return fmt.Errorf("list namespaces: %w", err)
	}
	plan := Plan(reqs, tenants, c.Reserved, c.TenantLabel, c.MaxReleases)
	if plan.Tripped != "" {
		c.report("not acting: %s", plan.Tripped)
		return errors.New(plan.Tripped)
	}
	verdicts := map[string]Verdict{}
	for _, v := range plan.Verdicts {
		verdicts[v.Request] = v
	}
	var errs []error
	for _, a := range plan.Actions {
		conflicts, err := c.W.ApplyLabels(ctx, a.Namespace, a.Labels)
		if len(conflicts) > 0 {
			// Another writer owns these keys with another value: leave them alone, apply the rest, tell the people.
			sort.Strings(conflicts)
			rest := map[string]string{}
			for k, v := range a.Labels {
				rest[k] = v
			}
			for _, k := range conflicts {
				delete(rest, k)
				for _, r := range reqs {
					if r.Namespace == a.Namespace && r.Key == k {
						verdicts[r.Name] = Verdict{r.Name, "Refused", "another writer owns this label with another value"}
					}
				}
			}
			a.Labels = rest
			_, err = c.W.ApplyLabels(ctx, a.Namespace, rest)
		}
		if err != nil {
			errs = append(errs, fmt.Errorf("apply %s: %w", a.Namespace, err))
			c.report("apply on %s failed: %v", a.Namespace, err)
			continue
		}
		if len(a.Releases) > 0 {
			c.report("namespace %s: released %s", a.Namespace, strings.Join(a.Releases, ","))
		}
	}
	for _, r := range reqs {
		v, refused := verdicts[r.Name]
		if !refused {
			v = Verdict{r.Name, "Applied", ""}
		}
		if v.Phase == r.Phase && v.Message == r.Message {
			continue
		}
		if err := c.W.SetStatus(ctx, r.Name, v.Phase, v.Message); err != nil {
			errs = append(errs, fmt.Errorf("status %s: %w", r.Name, err))
		}
	}
	return errors.Join(errs...)
}
