// Package descriptor builds and writes the run descriptor (design 3.6): what the runner pulled, installed and saw,
// as one JSON document in ConfigMap sandbox-descriptor in the run namespace and in one log line. It is
// informational and never read by the verdict path; it dies with the namespace.
package descriptor

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/images"
)

const (
	// ConfigMapName is the descriptor's ConfigMap, in the run namespace.
	ConfigMapName = "sandbox-descriptor"
	// Key is its one data key.
	Key = "descriptor.json"
	// Schema is the descriptor's version.
	Schema = 1
)

// Descriptor is the document.
type Descriptor struct {
	Schema    int       `json:"schema"`
	RunID     string    `json:"runId"`
	Blueprint string    `json:"blueprint"`
	Chart     Chart     `json:"chart"`
	Collector Collector `json:"collector"`
	Values    Values    `json:"values"`
	Objects   []Object  `json:"objects"`
	// Unwaited are the objects whose kind has no Ready condition and was not waited for.
	Unwaited  []string   `json:"unwaited"`
	Workloads []Workload `json:"workloads"`
	Images    []Image    `json:"images"`
	// UnknownKinds are kinds the cluster does not serve.
	UnknownKinds []string  `json:"unknownKinds,omitempty"`
	StartedAt    time.Time `json:"startedAt"`
	ReadyAt      time.Time `json:"readyAt"`
	// Metering is adapter or host. Declared is the declared metrics as the platform stamped them (JSON text), empty when
	// none are declared.
	Metering string `json:"metering"`
	Declared string `json:"declared"`
}

type Chart struct {
	URL     string `json:"url"`
	Version string `json:"version"`
	Digest  string `json:"digest"`
	// Shape is oci or repo. For repo, Digest is the sha256 of the .tgz, ArchiveDigest repeats what was verified, and
	// PulledManifestDigest, LayerDigest and TagResolvedTo are empty.
	Shape                string `json:"shape"`
	ArchiveDigest        string `json:"archiveDigest"`
	PulledManifestDigest string `json:"pulledManifestDigest"`
	LayerDigest          string `json:"layerDigest"`
	TagResolvedTo        string `json:"tagResolvedTo"`
}

type Collector struct {
	Chart   string `json:"chart"`
	Version string `json:"version"`
	Digest  string `json:"digest"`
}

type Values struct {
	SandboxValuesPresent bool   `json:"sandboxValuesPresent"`
	MergedSha256         string `json:"mergedSha256"`
}

type Object struct {
	Kind      string `json:"kind"`
	Name      string `json:"name"`
	Namespace string `json:"namespace,omitempty"`
	Hook      bool   `json:"hook"`
}

type Workload struct {
	Kind    string    `json:"kind"`
	Name    string    `json:"name"`
	ReadyAt time.Time `json:"readyAt"`
}

// Image is one image the release references: what the preflight probe resolved, and what the kubelet reports it
// ran (by digest), which is what an image index needs.
type Image struct {
	Ref            string `json:"ref"`
	ResolvedDigest string `json:"resolvedDigest,omitempty"`
	ProbeError     string `json:"probeError,omitempty"`
}

// Full is the descriptor plus what only exists once the workloads run: the image ids the kubelet reports.
type Full struct {
	Descriptor
	RunningImageIDs []string `json:"runningImageIDs"`
}

// FromProbes converts image probes.
func FromProbes(ps []images.Probe) []Image {
	out := make([]Image, 0, len(ps))
	for _, p := range ps {
		out = append(out, Image{Ref: p.Ref, ResolvedDigest: p.Digest, ProbeError: p.Error})
	}
	return out
}

// Writer stores a descriptor.
type Writer interface {
	Write(ctx context.Context, namespace string, d Full) error
}

// ConfigMapWriter writes ConfigMap sandbox-descriptor.
type ConfigMapWriter struct{ Kube kubernetes.Interface }

// Write creates the ConfigMap, or replaces its content if it exists.
func (w ConfigMapWriter) Write(ctx context.Context, namespace string, d Full) error {
	b, err := json.Marshal(d)
	if err != nil {
		return err
	}
	cm := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: ConfigMapName, Namespace: namespace},
		Data:       map[string]string{Key: string(b)},
	}
	_, err = w.Kube.CoreV1().ConfigMaps(namespace).Create(ctx, cm, metav1.CreateOptions{})
	if apierrors.IsAlreadyExists(err) {
		_, err = w.Kube.CoreV1().ConfigMaps(namespace).Update(ctx, cm, metav1.UpdateOptions{})
	}
	if err != nil {
		return fmt.Errorf("write descriptor: %w", err)
	}
	return nil
}

const (
	// ContractLabel marks a ConfigMap as a blueprint descriptor (the blueprint-contract chart's descriptor.label, whose
	// default is this key). The sandbox policy of that chart evaluates ConfigMaps that carry it with the value "true".
	ContractLabel = "krateo.io/blueprint-descriptor"
	// ContractSuffix follows the Helm release name in the name of the descriptor ConfigMap the blueprint chart renders:
	// <release>-blueprint-descriptor.
	ContractSuffix = "-blueprint-descriptor"
)

// ExpectedName is the name of the descriptor ConfigMap a blueprint chart renders for a Helm release. The runner installs
// the blueprint as release <blueprint>, so a conforming chart renders <blueprint>-blueprint-descriptor.
func ExpectedName(release string) string { return release + ContractSuffix }

// Lister lists the ConfigMaps labelled as blueprint descriptors in a namespace, by name.
type Lister interface {
	Descriptors(ctx context.Context, namespace string) ([]string, error)
}

// ConfigMapLister lists through the API server, in the run namespace only.
type ConfigMapLister struct{ Kube kubernetes.Interface }

// Descriptors returns the names of the ConfigMaps of namespace labelled ContractLabel=true, sorted by the API server.
func (l ConfigMapLister) Descriptors(ctx context.Context, namespace string) ([]string, error) {
	list, err := l.Kube.CoreV1().ConfigMaps(namespace).List(ctx, metav1.ListOptions{LabelSelector: ContractLabel + "=true"})
	if err != nil {
		return nil, fmt.Errorf("list descriptors: %w", err)
	}
	names := make([]string, 0, len(list.Items))
	for _, cm := range list.Items {
		names = append(names, cm.Name)
	}
	return names, nil
}
