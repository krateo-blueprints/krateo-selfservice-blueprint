// Package ready decides whether the objects of a release are ready (design 3.5). Helm's own --wait is not used:
// its failure does not name the workload, and the reason token must.
package ready

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
)

// PullFailAfter is how long a pod may sit in ErrImagePull or ImagePullBackOff before its workload fails at once
// instead of waiting out the timeout.
const PullFailAfter = 60 * time.Second

// Ref names an object of the release.
type Ref struct {
	APIVersion string
	Kind       string
	Name       string
}

// Key is "<kind>/<name>", lowercase: the form that goes into a reason token.
func (r Ref) Key() string { return strings.ToLower(r.Kind) + "/" + r.Name }

// Status is the readiness of one object at one moment.
type Status struct {
	Ref Ref
	// Ready: counts as ready. A kind that is not waited for is Ready and Unwaited.
	Ready bool
	// Unwaited: the runner cannot tell whether this object is ready (a kind with no Ready condition). Recorded in
	// the descriptor.
	Unwaited bool
	// Fatal: not ready and never going to be (a failed Job, an image that cannot be pulled for too long).
	Fatal bool
	Why   string
}

// Mapper turns a kind into its resource for the dynamic client.
type Mapper func(gvk schema.GroupVersionKind) (schema.GroupVersionResource, error)

// Checker reads the live state of the objects in one namespace.
type Checker struct {
	Kube      kubernetes.Interface
	Dynamic   dynamic.Interface
	Mapper    Mapper
	Namespace string
	Now       func() time.Time

	pullSince map[string]time.Time
}

// notWaited are the kinds the design never waits for.
var notWaited = map[string]bool{
	"Service": true, "Ingress": true, "ConfigMap": true, "Secret": true, "ServiceAccount": true, "Role": true,
	"RoleBinding": true, "HorizontalPodAutoscaler": true, "PodDisruptionBudget": true, "Endpoints": true,
	"ResourceQuota": true, "LimitRange": true, "EndpointSlice": true, "Lease": true,
}

// Check returns the status of every ref, sorted by key.
func (c *Checker) Check(ctx context.Context, refs []Ref) ([]Status, error) {
	if c.pullSince == nil {
		c.pullSince = map[string]time.Time{}
	}
	out := make([]Status, 0, len(refs))
	for _, r := range refs {
		s, err := c.one(ctx, r)
		if err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Ref.Key() < out[j].Ref.Key() })
	return out, nil
}

func (c *Checker) one(ctx context.Context, r Ref) (Status, error) {
	ns := c.Namespace
	st := Status{Ref: r}
	notReady := func(why string, a ...any) Status { st.Why = fmt.Sprintf(why, a...); return st }
	ok := func() Status { st.Ready = true; return st }
	notFound := func(err error) (Status, error) {
		if apierrors.IsNotFound(err) {
			return notReady("not found"), nil
		}
		return st, err
	}
	switch r.Kind {
	case "Deployment":
		d, err := c.Kube.AppsV1().Deployments(ns).Get(ctx, r.Name, metav1.GetOptions{})
		if err != nil {
			return notFound(err)
		}
		want := int32(1)
		if d.Spec.Replicas != nil {
			want = *d.Spec.Replicas
		}
		for _, cd := range d.Status.Conditions {
			if cd.Type == appsv1.DeploymentProgressing && cd.Reason == "ProgressDeadlineExceeded" {
				st.Fatal = true
				return notReady("progress deadline exceeded"), nil
			}
		}
		avail := false
		for _, cd := range d.Status.Conditions {
			if cd.Type == appsv1.DeploymentAvailable && cd.Status == corev1.ConditionTrue {
				avail = true
			}
		}
		if d.Status.ObservedGeneration < d.Generation || !avail || d.Status.AvailableReplicas < want {
			return c.workloadNotReady(ctx, st, d.Spec.Selector, "%d/%d replicas available", d.Status.AvailableReplicas, want)
		}
		c.clearPull(r)
		return ok(), nil
	case "StatefulSet":
		s, err := c.Kube.AppsV1().StatefulSets(ns).Get(ctx, r.Name, metav1.GetOptions{})
		if err != nil {
			return notFound(err)
		}
		want := int32(1)
		if s.Spec.Replicas != nil {
			want = *s.Spec.Replicas
		}
		if s.Status.ObservedGeneration < s.Generation || s.Status.ReadyReplicas != want || s.Status.UpdatedReplicas != want {
			return c.workloadNotReady(ctx, st, s.Spec.Selector, "%d/%d replicas ready", s.Status.ReadyReplicas, want)
		}
		c.clearPull(r)
		return ok(), nil
	case "DaemonSet":
		d, err := c.Kube.AppsV1().DaemonSets(ns).Get(ctx, r.Name, metav1.GetOptions{})
		if err != nil {
			return notFound(err)
		}
		if d.Status.ObservedGeneration < d.Generation || d.Status.NumberReady != d.Status.DesiredNumberScheduled {
			return c.workloadNotReady(ctx, st, d.Spec.Selector, "%d/%d pods ready", d.Status.NumberReady, d.Status.DesiredNumberScheduled)
		}
		c.clearPull(r)
		return ok(), nil
	case "Job":
		j, err := c.Kube.BatchV1().Jobs(ns).Get(ctx, r.Name, metav1.GetOptions{})
		if err != nil {
			return notFound(err)
		}
		for _, cd := range j.Status.Conditions {
			if cd.Status != corev1.ConditionTrue {
				continue
			}
			switch cd.Type {
			case batchv1.JobComplete:
				c.clearPull(r)
				return ok(), nil
			case batchv1.JobFailed:
				st.Fatal = true
				return notReady("job failed: %s", cd.Reason), nil
			}
		}
		return c.workloadNotReady(ctx, st, j.Spec.Selector, "not complete")
	case "CronJob":
		if _, err := c.Kube.BatchV1().CronJobs(ns).Get(ctx, r.Name, metav1.GetOptions{}); err != nil {
			return notFound(err)
		}
		return ok(), nil
	case "Pod":
		p, err := c.Kube.CoreV1().Pods(ns).Get(ctx, r.Name, metav1.GetOptions{})
		if err != nil {
			return notFound(err)
		}
		if p.Status.Phase == corev1.PodSucceeded {
			c.clearPull(r)
			return ok(), nil
		}
		for _, cd := range p.Status.Conditions {
			if cd.Type == corev1.PodReady && cd.Status == corev1.ConditionTrue {
				c.clearPull(r)
				return ok(), nil
			}
		}
		if p.Status.Phase == corev1.PodFailed {
			st.Fatal = true
			return notReady("pod failed"), nil
		}
		return c.podsNotReady(st, []corev1.Pod{*p}, "pod not ready"), nil
	case "PersistentVolumeClaim":
		pvc, err := c.Kube.CoreV1().PersistentVolumeClaims(ns).Get(ctx, r.Name, metav1.GetOptions{})
		if err != nil {
			return notFound(err)
		}
		if pvc.Status.Phase == corev1.ClaimBound {
			return ok(), nil
		}
		// A claim waiting for its first consumer binds when a consumer is scheduled. The runner may not read
		// StorageClasses (cluster-scoped), so the test is the consumer, not the binding mode: a claim that is not
		// bound is ready when a pod that mounts it has left Pending.
		pods, err := c.Kube.CoreV1().Pods(ns).List(ctx, metav1.ListOptions{})
		if err != nil {
			return st, err
		}
		for _, p := range pods.Items {
			for _, v := range p.Spec.Volumes {
				if v.PersistentVolumeClaim != nil && v.PersistentVolumeClaim.ClaimName == r.Name && p.Status.Phase != corev1.PodPending && p.Spec.NodeName != "" {
					return ok(), nil
				}
			}
		}
		return notReady("claim is %s", pvc.Status.Phase), nil
	}
	if notWaited[r.Kind] {
		st.Unwaited = false
		return ok(), nil
	}
	return c.other(ctx, st)
}

// other covers a kind the runner has no rule for: ready when its Ready condition is True; a kind that has none is
// not waited for and says so.
func (c *Checker) other(ctx context.Context, st Status) (Status, error) {
	r := st.Ref
	gv, err := schema.ParseGroupVersion(r.APIVersion)
	if err != nil || c.Dynamic == nil || c.Mapper == nil {
		st.Ready, st.Unwaited = true, true
		return st, nil
	}
	res, err := c.Mapper(gv.WithKind(r.Kind))
	if err != nil {
		st.Ready, st.Unwaited, st.Why = true, true, "no resource for kind"
		return st, nil
	}
	u, err := c.Dynamic.Resource(res).Namespace(c.Namespace).Get(ctx, r.Name, metav1.GetOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			st.Why = "not found"
			return st, nil
		}
		return st, err
	}
	conds, found, _ := unstructured.NestedSlice(u.Object, "status", "conditions")
	if found {
		for _, ci := range conds {
			cm, _ := ci.(map[string]any)
			if cm["type"] == "Ready" {
				if cm["status"] == "True" {
					st.Ready = true
					return st, nil
				}
				st.Why = fmt.Sprintf("Ready is %v: %v", cm["status"], cm["reason"])
				return st, nil
			}
		}
	}
	st.Ready, st.Unwaited = true, true
	return st, nil
}

func (c *Checker) workloadNotReady(ctx context.Context, st Status, sel *metav1.LabelSelector, why string, a ...any) (Status, error) {
	st.Why = fmt.Sprintf(why, a...)
	if sel == nil {
		return st, nil
	}
	s, err := metav1.LabelSelectorAsSelector(sel)
	if err != nil {
		return st, nil
	}
	pods, err := c.Kube.CoreV1().Pods(c.Namespace).List(ctx, metav1.ListOptions{LabelSelector: s.String()})
	if err != nil {
		return st, err
	}
	return c.podsNotReady(st, pods.Items, st.Why), nil
}

// podsNotReady applies the image-pull fast path: a pod that has been in ErrImagePull or ImagePullBackOff for over
// PullFailAfter fails the workload now.
func (c *Checker) podsNotReady(st Status, pods []corev1.Pod, why string) Status {
	st.Why = why
	key := st.Ref.Key()
	pulling := ""
	for _, p := range pods {
		for _, cs := range append(append([]corev1.ContainerStatus{}, p.Status.InitContainerStatuses...), p.Status.ContainerStatuses...) {
			if w := cs.State.Waiting; w != nil && (w.Reason == "ErrImagePull" || w.Reason == "ImagePullBackOff" || w.Reason == "InvalidImageName") {
				pulling = fmt.Sprintf("pod %s: %s: %s", p.Name, w.Reason, w.Message)
			}
		}
	}
	if pulling == "" {
		delete(c.pullSince, key)
		return st
	}
	st.Why = pulling
	now := c.now()
	since, ok := c.pullSince[key]
	if !ok {
		c.pullSince[key] = now
		return st
	}
	if now.Sub(since) > PullFailAfter {
		st.Fatal = true
	}
	return st
}

func (c *Checker) clearPull(r Ref) { delete(c.pullSince, r.Key()) }

func (c *Checker) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

// ImageIDs lists the image each container of the namespace's pods actually runs, by digest, as the kubelet
// reports it.
func (c *Checker) ImageIDs(ctx context.Context) ([]string, error) {
	pods, err := c.Kube.CoreV1().Pods(c.Namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	var out []string
	for _, p := range pods.Items {
		for _, cs := range append(append([]corev1.ContainerStatus{}, p.Status.InitContainerStatuses...), p.Status.ContainerStatuses...) {
			if cs.ImageID != "" && !seen[cs.ImageID] {
				seen[cs.ImageID] = true
				out = append(out, cs.ImageID)
			}
		}
	}
	sort.Strings(out)
	return out, nil
}
