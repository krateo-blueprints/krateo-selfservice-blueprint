package ready

import (
	"context"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynfake "k8s.io/client-go/dynamic/fake"
	kubefake "k8s.io/client-go/kubernetes/fake"
)

const ns = "bp-sbx-r0123456789ab"

func i32(n int32) *int32 { return &n }

func meta(name string) metav1.ObjectMeta {
	return metav1.ObjectMeta{Name: name, Namespace: ns, Generation: 2}
}

var sel = &metav1.LabelSelector{MatchLabels: map[string]string{"app": "web"}}

func cond(t string, s corev1.ConditionStatus, reason string) appsv1.DeploymentCondition {
	return appsv1.DeploymentCondition{Type: appsv1.DeploymentConditionType(t), Status: s, Reason: reason}
}

func deploy(name string, replicas, available int32, gen int64, conds ...appsv1.DeploymentCondition) *appsv1.Deployment {
	return &appsv1.Deployment{ObjectMeta: meta(name),
		Spec:   appsv1.DeploymentSpec{Replicas: i32(replicas), Selector: sel},
		Status: appsv1.DeploymentStatus{ObservedGeneration: gen, AvailableReplicas: available, Conditions: conds}}
}

func check(t *testing.T, c *Checker, r Ref) Status {
	t.Helper()
	s, err := c.Check(context.Background(), []Ref{r})
	require.NoError(t, err)
	return s[0]
}

func TestKinds(t *testing.T) {
	avail := cond("Available", corev1.ConditionTrue, "")
	podReady := corev1.PodCondition{Type: corev1.PodReady, Status: corev1.ConditionTrue}
	cases := []struct {
		name         string
		obj          runtime.Object
		ref          Ref
		ready, fatal bool
		unwaited     bool
	}{
		{"deployment ready", deploy("web", 2, 2, 2, avail), Ref{"apps/v1", "Deployment", "web"}, true, false, false},
		{"deployment not available", deploy("web", 2, 1, 2, avail), Ref{"apps/v1", "Deployment", "web"}, false, false, false},
		{"deployment available condition false", deploy("web", 1, 1, 2, cond("Available", corev1.ConditionFalse, "")), Ref{"apps/v1", "Deployment", "web"}, false, false, false},
		{"deployment generation not observed", deploy("web", 1, 1, 1, avail), Ref{"apps/v1", "Deployment", "web"}, false, false, false},
		{"deployment progress deadline exceeded", deploy("web", 1, 0, 2, cond("Progressing", corev1.ConditionFalse, "ProgressDeadlineExceeded")), Ref{"apps/v1", "Deployment", "web"}, false, true, false},
		{"deployment scaled to zero is ready", deploy("web", 0, 0, 2, avail), Ref{"apps/v1", "Deployment", "web"}, true, false, false},
		{"deployment absent", nil, Ref{"apps/v1", "Deployment", "web"}, false, false, false},
		{"statefulset ready", &appsv1.StatefulSet{ObjectMeta: meta("db"), Spec: appsv1.StatefulSetSpec{Replicas: i32(2), Selector: sel},
			Status: appsv1.StatefulSetStatus{ObservedGeneration: 2, ReadyReplicas: 2, UpdatedReplicas: 2}}, Ref{"apps/v1", "StatefulSet", "db"}, true, false, false},
		{"statefulset not updated", &appsv1.StatefulSet{ObjectMeta: meta("db"), Spec: appsv1.StatefulSetSpec{Replicas: i32(2), Selector: sel},
			Status: appsv1.StatefulSetStatus{ObservedGeneration: 2, ReadyReplicas: 2, UpdatedReplicas: 1}}, Ref{"apps/v1", "StatefulSet", "db"}, false, false, false},
		{"daemonset ready", &appsv1.DaemonSet{ObjectMeta: meta("ds"), Spec: appsv1.DaemonSetSpec{Selector: sel},
			Status: appsv1.DaemonSetStatus{ObservedGeneration: 2, NumberReady: 3, DesiredNumberScheduled: 3}}, Ref{"apps/v1", "DaemonSet", "ds"}, true, false, false},
		{"daemonset with no desired pods is ready", &appsv1.DaemonSet{ObjectMeta: meta("ds"), Spec: appsv1.DaemonSetSpec{Selector: sel},
			Status: appsv1.DaemonSetStatus{ObservedGeneration: 2}}, Ref{"apps/v1", "DaemonSet", "ds"}, true, false, false},
		{"daemonset not ready", &appsv1.DaemonSet{ObjectMeta: meta("ds"), Spec: appsv1.DaemonSetSpec{Selector: sel},
			Status: appsv1.DaemonSetStatus{ObservedGeneration: 2, NumberReady: 1, DesiredNumberScheduled: 3}}, Ref{"apps/v1", "DaemonSet", "ds"}, false, false, false},
		{"job complete", &batchv1.Job{ObjectMeta: meta("j"), Status: batchv1.JobStatus{Conditions: []batchv1.JobCondition{{Type: batchv1.JobComplete, Status: corev1.ConditionTrue}}}},
			Ref{"batch/v1", "Job", "j"}, true, false, false},
		{"job running", &batchv1.Job{ObjectMeta: meta("j")}, Ref{"batch/v1", "Job", "j"}, false, false, false},
		{"job failed is fatal", &batchv1.Job{ObjectMeta: meta("j"), Status: batchv1.JobStatus{Conditions: []batchv1.JobCondition{{Type: batchv1.JobFailed, Status: corev1.ConditionTrue, Reason: "BackoffLimitExceeded"}}}},
			Ref{"batch/v1", "Job", "j"}, false, true, false},
		{"cronjob exists", &batchv1.CronJob{ObjectMeta: meta("cj")}, Ref{"batch/v1", "CronJob", "cj"}, true, false, false},
		{"cronjob absent", nil, Ref{"batch/v1", "CronJob", "cj"}, false, false, false},
		{"pod ready", &corev1.Pod{ObjectMeta: meta("p"), Status: corev1.PodStatus{Conditions: []corev1.PodCondition{podReady}}}, Ref{"v1", "Pod", "p"}, true, false, false},
		{"pod succeeded", &corev1.Pod{ObjectMeta: meta("p"), Status: corev1.PodStatus{Phase: corev1.PodSucceeded}}, Ref{"v1", "Pod", "p"}, true, false, false},
		{"pod pending", &corev1.Pod{ObjectMeta: meta("p"), Status: corev1.PodStatus{Phase: corev1.PodPending}}, Ref{"v1", "Pod", "p"}, false, false, false},
		{"pod failed", &corev1.Pod{ObjectMeta: meta("p"), Status: corev1.PodStatus{Phase: corev1.PodFailed}}, Ref{"v1", "Pod", "p"}, false, true, false},
		{"pvc bound", &corev1.PersistentVolumeClaim{ObjectMeta: meta("data"), Status: corev1.PersistentVolumeClaimStatus{Phase: corev1.ClaimBound}}, Ref{"v1", "PersistentVolumeClaim", "data"}, true, false, false},
		{"pvc pending with no consumer", &corev1.PersistentVolumeClaim{ObjectMeta: meta("data"), Status: corev1.PersistentVolumeClaimStatus{Phase: corev1.ClaimPending}}, Ref{"v1", "PersistentVolumeClaim", "data"}, false, false, false},
		{"service is not waited", &corev1.Service{ObjectMeta: meta("s")}, Ref{"v1", "Service", "s"}, true, false, false},
		{"configmap is not waited", nil, Ref{"v1", "ConfigMap", "c"}, true, false, false},
		{"role is not waited", nil, Ref{"rbac.authorization.k8s.io/v1", "Role", "r"}, true, false, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var objs []runtime.Object
			if c.obj != nil {
				objs = append(objs, c.obj)
			}
			ch := &Checker{Kube: kubefake.NewSimpleClientset(objs...), Namespace: ns}
			s := check(t, ch, c.ref)
			require.Equal(t, c.ready, s.Ready, s.Why)
			require.Equal(t, c.fatal, s.Fatal, s.Why)
			require.Equal(t, c.unwaited, s.Unwaited)
		})
	}
}

func TestPVCWaitingForFirstConsumer(t *testing.T) {
	pvc := &corev1.PersistentVolumeClaim{ObjectMeta: meta("data"), Status: corev1.PersistentVolumeClaimStatus{Phase: corev1.ClaimPending}}
	consumer := func(phase corev1.PodPhase, node string) *corev1.Pod {
		return &corev1.Pod{ObjectMeta: meta("c"), Spec: corev1.PodSpec{NodeName: node, Volumes: []corev1.Volume{{Name: "v",
			VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "data"}}}}},
			Status: corev1.PodStatus{Phase: phase}}
	}
	r := Ref{"v1", "PersistentVolumeClaim", "data"}
	for _, c := range []struct {
		name  string
		pod   *corev1.Pod
		ready bool
	}{
		{"consumer still pending", consumer(corev1.PodPending, ""), false},
		{"consumer scheduled and running", consumer(corev1.PodRunning, "node-1"), true},
	} {
		t.Run(c.name, func(t *testing.T) {
			ch := &Checker{Kube: kubefake.NewSimpleClientset(pvc, c.pod), Namespace: ns}
			require.Equal(t, c.ready, check(t, ch, r).Ready)
		})
	}
}

var mapper = func(g schema.GroupVersionKind) (schema.GroupVersionResource, error) {
	return schema.GroupVersionResource{Group: g.Group, Version: g.Version, Resource: "widgets"}, nil
}

func widget(conds ...any) *unstructured.Unstructured {
	u := &unstructured.Unstructured{Object: map[string]any{"apiVersion": "example.io/v1", "kind": "Widget",
		"metadata": map[string]any{"name": "w", "namespace": ns}}}
	if conds != nil {
		u.Object["status"] = map[string]any{"conditions": conds}
	}
	return u
}

func TestOtherKinds(t *testing.T) {
	ref := Ref{"example.io/v1", "Widget", "w"}
	cond := func(s string) map[string]any { return map[string]any{"type": "Ready", "status": s, "reason": "R"} }
	cases := []struct {
		name            string
		obj             *unstructured.Unstructured
		ready, unwaited bool
	}{
		{"ready condition true", widget(cond("True")), true, false},
		{"ready condition false", widget(cond("False")), false, false},
		{"other conditions only: not waited", widget(map[string]any{"type": "Synced", "status": "True"}), true, true},
		{"no status: not waited", widget(), true, true},
		{"absent", nil, false, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			scheme := runtime.NewScheme()
			var objs []runtime.Object
			if c.obj != nil {
				objs = append(objs, c.obj)
			}
			dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, map[schema.GroupVersionResource]string{
				{Group: "example.io", Version: "v1", Resource: "widgets"}: "WidgetList"}, objs...)
			ch := &Checker{Kube: kubefake.NewSimpleClientset(), Dynamic: dyn, Mapper: mapper, Namespace: ns}
			s := check(t, ch, ref)
			require.Equal(t, c.ready, s.Ready, s.Why)
			require.Equal(t, c.unwaited, s.Unwaited)
		})
	}
	t.Run("unmappable kind is listed as unwaited", func(t *testing.T) {
		ch := &Checker{Kube: kubefake.NewSimpleClientset(), Dynamic: dynfake.NewSimpleDynamicClient(runtime.NewScheme()),
			Mapper: func(schema.GroupVersionKind) (schema.GroupVersionResource, error) {
				return schema.GroupVersionResource{}, context.Canceled
			},
			Namespace: ns}
		s := check(t, ch, ref)
		require.True(t, s.Ready)
		require.True(t, s.Unwaited)
	})
}

func pullingPod(name, reason string) *corev1.Pod {
	return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, Labels: map[string]string{"app": "web"}},
		Status: corev1.PodStatus{ContainerStatuses: []corev1.ContainerStatus{{State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: reason, Message: "pull access denied"}}}}}}
}

func TestImagePullFastPath(t *testing.T) {
	now := time.Date(2026, 12, 5, 10, 0, 0, 0, time.UTC)
	ref := Ref{"apps/v1", "Deployment", "web"}
	for _, reason := range []string{"ErrImagePull", "ImagePullBackOff", "InvalidImageName"} {
		t.Run(reason, func(t *testing.T) {
			ch := &Checker{Kube: kubefake.NewSimpleClientset(deploy("web", 1, 0, 2), pullingPod("web-1", reason)), Namespace: ns, Now: func() time.Time { return now }}
			s := check(t, ch, ref)
			require.False(t, s.Ready)
			require.False(t, s.Fatal, "the first sighting only starts the clock")
			require.Contains(t, s.Why, reason)
			now = now.Add(PullFailAfter - time.Second)
			require.False(t, check(t, ch, ref).Fatal, "not yet 60 s")
			now = now.Add(2 * time.Second)
			s = check(t, ch, ref)
			require.True(t, s.Fatal, "over 60 s in %s", reason)
		})
	}
	t.Run("a pull that recovers resets the clock", func(t *testing.T) {
		kube := kubefake.NewSimpleClientset(deploy("web", 1, 0, 2), pullingPod("web-1", "ImagePullBackOff"))
		ch := &Checker{Kube: kube, Namespace: ns, Now: func() time.Time { return now }}
		check(t, ch, ref)
		now = now.Add(50 * time.Second)
		require.NoError(t, kube.CoreV1().Pods(ns).Delete(context.Background(), "web-1", metav1.DeleteOptions{}))
		require.False(t, check(t, ch, ref).Fatal)
		_, err := kube.CoreV1().Pods(ns).Create(context.Background(), pullingPod("web-2", "ImagePullBackOff"), metav1.CreateOptions{})
		require.NoError(t, err)
		now = now.Add(50 * time.Second) // 100 s since the first sighting, 0 s since the new one
		require.False(t, check(t, ch, ref).Fatal)
	})
}

func TestCheckSortsByKey(t *testing.T) {
	ch := &Checker{Kube: kubefake.NewSimpleClientset(), Namespace: ns}
	got, err := ch.Check(context.Background(), []Ref{{"apps/v1", "StatefulSet", "b"}, {"apps/v1", "Deployment", "z"}, {"apps/v1", "Deployment", "a"}})
	require.NoError(t, err)
	require.Equal(t, []string{"deployment/a", "deployment/z", "statefulset/b"}, []string{got[0].Ref.Key(), got[1].Ref.Key(), got[2].Ref.Key()})
}

func TestImageIDs(t *testing.T) {
	p := func(name string, ids ...string) *corev1.Pod {
		pod := &corev1.Pod{ObjectMeta: meta(name)}
		for _, id := range ids {
			pod.Status.ContainerStatuses = append(pod.Status.ContainerStatuses, corev1.ContainerStatus{ImageID: id})
		}
		pod.Status.InitContainerStatuses = []corev1.ContainerStatus{{ImageID: "docker.io/x/init@sha256:1"}}
		return pod
	}
	ch := &Checker{Kube: kubefake.NewSimpleClientset(p("a", "docker.io/x/web@sha256:2", ""), p("b", "docker.io/x/web@sha256:2")), Namespace: ns}
	ids, err := ch.ImageIDs(context.Background())
	require.NoError(t, err)
	require.Equal(t, []string{"docker.io/x/init@sha256:1", "docker.io/x/web@sha256:2"}, ids)
}
