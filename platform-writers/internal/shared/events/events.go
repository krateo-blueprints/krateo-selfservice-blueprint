// Package events emits core/v1 Events about an object. Events are best effort: a failure to emit never changes what a command does.
package events

import (
	"context"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// Recorder writes Events in one namespace for one component.
type Recorder struct {
	Core      kubernetes.Interface
	Component string
	Now       func() time.Time
}

// Emit records an event of type Normal or Warning about a ConfigMap in namespace ns.
func (r *Recorder) Emit(ctx context.Context, ns, configMapName, uid, typ, reason, message string) {
	now := time.Now
	if r.Now != nil {
		now = r.Now
	}
	t := metav1.NewTime(now())
	if len(message) > 900 {
		message = message[:900]
	}
	ev := &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{GenerateName: r.Component + "-", Namespace: ns},
		InvolvedObject: corev1.ObjectReference{
			Kind: "ConfigMap", Namespace: ns, Name: configMapName, UID: uidOf(uid), APIVersion: "v1",
		},
		Reason: reason, Message: message, Type: typ,
		FirstTimestamp: t, LastTimestamp: t, Count: 1,
		Source: corev1.EventSource{Component: r.Component},
	}
	_, _ = r.Core.CoreV1().Events(ns).Create(ctx, ev, metav1.CreateOptions{})
}
