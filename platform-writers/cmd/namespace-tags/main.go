// Command namespace-tag-setter keeps the labels that NamespaceTagRequest objects ask for on tenant namespaces.
//
// Rule: the labels this program owns on a namespace are exactly the union of the live requests for it. It applies them
// with its own server-side-apply field manager and never forces ownership, so it can only remove a label it owns and
// never takes one somebody else set. A reading of the requests or of the namespaces that fails or is incomplete ends
// the pass without a change.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/namespacetags"
)

var requestGVR = schema.GroupVersionResource{Group: "governance.krateo.io", Version: "v1", Resource: "namespacetagrequests"}

type cluster struct {
	kube        kubernetes.Interface
	dyn         dynamic.Interface
	reqNS       string
	manager     string
	tenantLabel string
	pageSize    int64
}

func (c *cluster) ListRequests(ctx context.Context) ([]namespacetags.Request, error) {
	var out []namespacetags.Request
	cont := ""
	for {
		l, err := c.dyn.Resource(requestGVR).Namespace(c.reqNS).List(ctx, metav1.ListOptions{Limit: c.pageSize, Continue: cont})
		if err != nil {
			return nil, err
		}
		for _, u := range l.Items {
			spec, _, _ := nestedMap(u.Object, "spec")
			st, _, _ := nestedMap(u.Object, "status")
			out = append(out, namespacetags.Request{
				Name: u.GetName(), Namespace: str(spec["namespace"]), Key: str(spec["key"]), Value: str(spec["value"]),
				Phase: str(st["phase"]), Message: str(st["message"]),
			})
		}
		cont = l.GetContinue()
		if cont == "" {
			return out, nil
		}
	}
}

func (c *cluster) ListTenantNamespaces(ctx context.Context) (map[string]namespacetags.Namespace, error) {
	out := map[string]namespacetags.Namespace{}
	cont := ""
	for {
		l, err := c.kube.CoreV1().Namespaces().List(ctx, metav1.ListOptions{LabelSelector: c.tenantLabel + "=true", Limit: c.pageSize, Continue: cont})
		if err != nil {
			return nil, err
		}
		for _, n := range l.Items {
			if n.DeletionTimestamp != nil {
				continue
			}
			out[n.Name] = namespacetags.Namespace{Name: n.Name, Labels: n.Labels, Owned: namespacetags.OwnedLabelKeys(n.ManagedFields, c.manager)}
		}
		cont = l.Continue
		if cont == "" {
			return out, nil
		}
	}
}

func (c *cluster) ApplyLabels(ctx context.Context, ns string, labels map[string]string) ([]string, error) {
	meta := map[string]any{"name": ns}
	if len(labels) > 0 {
		meta["labels"] = labels
	}
	body, _ := json.Marshal(map[string]any{"apiVersion": "v1", "kind": "Namespace", "metadata": meta})
	force := false
	_, err := c.kube.CoreV1().Namespaces().Patch(ctx, ns, types.ApplyPatchType, body, metav1.PatchOptions{FieldManager: c.manager, Force: &force})
	if err == nil {
		return nil, nil
	}
	if apierrors.IsConflict(err) {
		var keys []string
		if se, ok := err.(*apierrors.StatusError); ok && se.ErrStatus.Details != nil {
			for _, cause := range se.ErrStatus.Details.Causes {
				if k, ok := strings.CutPrefix(cause.Field, ".metadata.labels."); ok {
					keys = append(keys, k)
				}
			}
		}
		if len(keys) > 0 {
			return keys, err
		}
	}
	return nil, err
}

func (c *cluster) SetStatus(ctx context.Context, request, phase, message string) error {
	body, _ := json.Marshal(map[string]any{"status": map[string]any{"phase": phase, "message": message}})
	_, err := c.dyn.Resource(requestGVR).Namespace(c.reqNS).Patch(ctx, request, types.MergePatchType, body, metav1.PatchOptions{FieldManager: c.manager + "-status"}, "status")
	if apierrors.IsNotFound(err) {
		return nil // deleted meanwhile
	}
	return err
}

func nestedMap(o map[string]any, k string) (map[string]any, bool, error) {
	m, ok := o[k].(map[string]any)
	if !ok {
		return map[string]any{}, false, nil
	}
	return m, true, nil
}

func str(v any) string { s, _ := v.(string); return s }

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func main() {
	var cfg *rest.Config
	var err error
	if kc := os.Getenv("KUBECONFIG"); kc != "" {
		cfg, err = clientcmd.BuildConfigFromFlags("", kc)
	} else {
		cfg, err = rest.InClusterConfig()
	}
	if err != nil {
		log.Fatalf("config: %v", err)
	}
	cfg.QPS, cfg.Burst = 20, 40
	c := &cluster{
		kube: kubernetes.NewForConfigOrDie(cfg), dyn: dynamic.NewForConfigOrDie(cfg),
		reqNS: env("REQUEST_NAMESPACE", "tag-requests"), manager: env("FIELD_MANAGER", "krateo-tag-setter"),
		tenantLabel: env("TENANT_LABEL", "krateo.io/tenant"), pageSize: 200,
	}
	interval, _ := time.ParseDuration(env("INTERVAL", "5s"))
	maxRel, _ := strconv.Atoi(env("MAX_RELEASES_PER_PASS", "50"))
	guard := env("REQUIRE_BINDING", "namespace-tag-setter-guard") // the admission binding that limits this account
	rec := &namespacetags.Reconciler{
		R: c, W: c, TenantLabel: c.tenantLabel, MaxReleases: maxRel,
		Reserved: strings.Split(env("RESERVED_KEY_PARTS", "kubernetes.io/,k8s.io/,krateo.io/"), ","),
		Report:   func(s string) { log.Print(s) },
	}
	var lastOK, passes, failures atomic.Int64
	go func() {
		mux := http.NewServeMux()
		mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, "ok") })
		mux.HandleFunc("/metrics", func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprintf(w, "namespace_tag_setter_passes_total %d\nnamespace_tag_setter_failures_total %d\nnamespace_tag_setter_last_success_timestamp_seconds %d\n", passes.Load(), failures.Load(), lastOK.Load())
		})
		log.Fatal(http.ListenAndServe(env("LISTEN", ":8080"), mux))
	}()
	ctx := context.Background()
	for {
		passes.Add(1)
		// Never act without the admission rule that limits this account: without it the account could patch anything.
		if _, gerr := c.kube.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Get(ctx, guard, metav1.GetOptions{}); gerr != nil {
			failures.Add(1)
			log.Printf("not acting: the admission binding %q cannot be read: %v", guard, gerr)
		} else if perr := rec.Pass(ctx); perr != nil {
			failures.Add(1)
			log.Printf("pass failed: %v", perr)
		} else {
			lastOK.Store(time.Now().Unix())
		}
		time.Sleep(interval)
	}
}
