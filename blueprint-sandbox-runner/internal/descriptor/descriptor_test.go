package descriptor

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	kubefake "k8s.io/client-go/kubernetes/fake"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/images"
)

func TestConfigMapWriterCreatesThenReplaces(t *testing.T) {
	kube := kubefake.NewSimpleClientset()
	w := ConfigMapWriter{Kube: kube}
	d := Full{Descriptor: Descriptor{Schema: Schema, RunID: "r1", Blueprint: "web"}, RunningImageIDs: []string{"a@sha256:1"}}
	require.NoError(t, w.Write(context.Background(), "bp-sbx-r1", d))
	cm, err := kube.CoreV1().ConfigMaps("bp-sbx-r1").Get(context.Background(), ConfigMapName, metav1.GetOptions{})
	require.NoError(t, err)
	var got Full
	require.NoError(t, json.Unmarshal([]byte(cm.Data[Key]), &got))
	require.Equal(t, "web", got.Blueprint)
	require.Equal(t, []string{"a@sha256:1"}, got.RunningImageIDs)

	d.Blueprint = "web2"
	require.NoError(t, w.Write(context.Background(), "bp-sbx-r1", d))
	cm, _ = kube.CoreV1().ConfigMaps("bp-sbx-r1").Get(context.Background(), ConfigMapName, metav1.GetOptions{})
	require.Contains(t, cm.Data[Key], `"web2"`)
}

func TestFromProbes(t *testing.T) {
	got := FromProbes([]images.Probe{{Ref: "a:1", Digest: "sha256:1"}, {Ref: "b:1", Error: "denied"}})
	require.Equal(t, []Image{{Ref: "a:1", ResolvedDigest: "sha256:1"}, {Ref: "b:1", ProbeError: "denied"}}, got)
}

func TestConfigMapListerSeesLabelledConfigMapsOfTheRunNamespaceOnly(t *testing.T) {
	cm := func(ns, name string, labels map[string]string) *corev1.ConfigMap {
		return &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name, Labels: labels}}
	}
	kube := kubefake.NewSimpleClientset(
		cm("bp-sbx-r1", "web-blueprint-descriptor", map[string]string{ContractLabel: "true"}),
		cm("bp-sbx-r1", "unlabelled", nil),
		cm("bp-sbx-r1", "other-label", map[string]string{"app": "x"}),
		cm("bp-sbx-r2", "elsewhere-blueprint-descriptor", map[string]string{ContractLabel: "true"}),
	)
	got, err := ConfigMapLister{Kube: kube}.Descriptors(context.Background(), "bp-sbx-r1")
	require.NoError(t, err)
	require.Equal(t, []string{"web-blueprint-descriptor"}, got)
	got, err = ConfigMapLister{Kube: kube}.Descriptors(context.Background(), "bp-sbx-r3")
	require.NoError(t, err)
	require.Empty(t, got)
	require.Equal(t, "web-blueprint-descriptor", ExpectedName("web"))
}
