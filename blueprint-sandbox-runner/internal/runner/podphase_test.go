package runner

import (
	"context"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func TestPodPhaseSetsTwoAnnotationsOnItsOwnPodInUTC(t *testing.T) {
	kube := fake.NewSimpleClientset(&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "p", Namespace: "ns",
		Annotations: map[string]string{"krateo.io/sandbox-reason": "keep"}}})
	at := time.Date(2026, 12, 16, 12, 30, 5, 0, time.FixedZone("x", 3600))
	require.NoError(t, PodPhase{Kube: kube, Namespace: "ns", Pod: "p"}.SetPhase(context.Background(), PhaseTesting, at))
	got, err := kube.CoreV1().Pods("ns").Get(context.Background(), "p", metav1.GetOptions{})
	require.NoError(t, err)
	require.Equal(t, map[string]string{"krateo.io/sandbox-reason": "keep", "krateo.io/sandbox-phase": "testing",
		"krateo.io/sandbox-phase-at": "2026-12-16T11:30:05Z"}, got.Annotations)
}
