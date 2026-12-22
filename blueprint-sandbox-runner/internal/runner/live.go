package runner

import (
	"context"
	"encoding/json"
	"fmt"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"time"

	"helm.sh/helm/v3/pkg/action"
	helmchart "helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chartutil"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/cli-runtime/pkg/genericclioptions"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/restmapper"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/classify"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/helmx"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/ready"
)

// SystemClock is the wall clock.
type SystemClock struct{}

func (SystemClock) Now() time.Time { return time.Now() }

func (SystemClock) Sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return context.Cause(ctx)
	case <-t.C:
		return nil
	}
}

// Live is the production wiring against the cluster the process runs in.
type Live struct {
	Getter genericclioptions.RESTClientGetter
	Kube   kubernetes.Interface
	// Namespace is the run namespace: where Helm keeps its release records and the readiness checks look.
	Namespace string
}

// NewLive builds the clients from a REST client getter (in-cluster, or a kubeconfig for a developer).
func NewLive(getter genericclioptions.RESTClientGetter, namespace string) (*Live, error) {
	rc, err := getter.ToRESTConfig()
	if err != nil {
		return nil, fmt.Errorf("rest config: %w", err)
	}
	kube, err := kubernetes.NewForConfig(rc)
	if err != nil {
		return nil, err
	}
	return &Live{Getter: getter, Kube: kube, Namespace: namespace}, nil
}

// Capabilities implements Cluster.
func (l *Live) Capabilities(context.Context) (*chartutil.Capabilities, error) {
	return helmx.Cluster{Getter: l.Getter}.Capabilities()
}

// Scoper implements Cluster.
func (l *Live) Scoper(context.Context) (classify.Scoper, error) {
	dc, err := helmx.Cluster{Getter: l.Getter}.Discovery()
	if err != nil {
		return nil, err
	}
	return classify.NewDiscoveryScoper(dc)
}

// Render implements Cluster: the Helm engine with a live lookup, under the runner's own namespaced credentials.
func (l *Live) Render() chart.Renderer {
	rc, err := l.Getter.ToRESTConfig()
	if err != nil {
		return func(*helmchart.Chart, chartutil.Values) (map[string]string, error) { return nil, err }
	}
	return helmx.RenderFunc(rc)
}

// Installer is Helm with release records in Secrets of the run namespace.
func (l *Live) Installer() helmx.Installer {
	return helmx.Real{Config: func(namespace string) (*action.Configuration, error) {
		cfg := new(action.Configuration)
		if err := cfg.Init(l.Getter, namespace, "secret", func(string, ...interface{}) {}); err != nil {
			return nil, err
		}
		return cfg, nil
	}}
}

// Checker is the readiness checker of the run namespace.
func (l *Live) Checker() (*ready.Checker, error) {
	rc, err := l.Getter.ToRESTConfig()
	if err != nil {
		return nil, err
	}
	dyn, err := dynamic.NewForConfig(rc)
	if err != nil {
		return nil, err
	}
	dc, err := l.Getter.ToDiscoveryClient()
	if err != nil {
		return nil, err
	}
	rm := restmapper.NewDeferredDiscoveryRESTMapper(dc)
	return &ready.Checker{
		Kube: l.Kube, Dynamic: dyn, Namespace: l.Namespace,
		Mapper: func(gvk schema.GroupVersionKind) (schema.GroupVersionResource, error) {
			m, err := rm.RESTMapping(gvk.GroupKind(), gvk.Version)
			if err != nil {
				return schema.GroupVersionResource{}, err
			}
			return m.Resource, nil
		},
	}, nil
}

// Annotations of the runner's own pod that record where the run is. They sit beside krateo.io/sandbox-reason and are
// protected by the same guard (the runner of the run, on its own pod, only).
const (
	PhaseAnnotation   = "krateo.io/sandbox-phase"
	PhaseAtAnnotation = "krateo.io/sandbox-phase-at"
)

// PodPhase records the phase on the runner's own pod.
type PodPhase struct {
	Kube           kubernetes.Interface
	Namespace, Pod string
}

// SetPhase implements Phaser: one merge patch of the two annotations, the time in UTC (RFC 3339).
func (p PodPhase) SetPhase(ctx context.Context, phase string, at time.Time) error {
	patch, err := json.Marshal(map[string]any{"metadata": map[string]any{"annotations": map[string]string{
		PhaseAnnotation: phase, PhaseAtAnnotation: at.UTC().Format(time.RFC3339)}}})
	if err != nil {
		return err
	}
	_, err = p.Kube.CoreV1().Pods(p.Namespace).Patch(ctx, p.Pod, types.MergePatchType, patch, metav1.PatchOptions{})
	return err
}

// PodAnnotator sets one annotation on the runner's own pod (the same pod, and the same guard, as PodPhase).
type PodAnnotator struct {
	Kube           kubernetes.Interface
	Namespace, Pod string
}

// SetAnnotation implements Annotator: one merge patch.
func (p PodAnnotator) SetAnnotation(ctx context.Context, key, value string) error {
	patch, err := json.Marshal(map[string]any{"metadata": map[string]any{"annotations": map[string]string{key: value}}})
	if err != nil {
		return err
	}
	_, err = p.Kube.CoreV1().Pods(p.Namespace).Patch(ctx, p.Pod, types.MergePatchType, patch, metav1.PatchOptions{})
	return err
}

// ConfigMapTyped reads the run's copy of the typed values through the API server, in the run namespace only.
type ConfigMapTyped struct{ Kube kubernetes.Interface }

// Typed implements TypedReader.
func (r ConfigMapTyped) Typed(ctx context.Context, namespace string) ([]byte, bool, error) {
	cm, err := r.Kube.CoreV1().ConfigMaps(namespace).Get(ctx, TypedValuesConfigMap, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	v, ok := cm.Data[TypedValuesKey]
	return []byte(v), ok, nil
}
