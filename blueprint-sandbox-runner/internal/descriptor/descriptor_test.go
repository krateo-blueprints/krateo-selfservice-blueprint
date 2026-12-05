package descriptor

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/require"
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
