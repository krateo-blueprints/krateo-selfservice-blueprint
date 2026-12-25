package verdict

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// ResultPrefix names the result ConfigMap: sandbox-verdict-<runId>.
const ResultPrefix = "sandbox-verdict-"

// Deps is what Run needs from the world.
type Deps struct {
	Kube  kubernetes.Interface
	HTTP  *http.Client
	Log   *slog.Logger
	Sleep func(context.Context, time.Duration) error
	// Creds loads the login; called once, first, and only for an adapter-metered run.
	Creds func() (Creds, error)
}

// Sleep waits d or until ctx ends.
func Sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// Run waits for the runner Job to end, then:
//   - runner Failed: writes nothing and returns nil; the write-back reads the runner's own reason.
//   - runner Complete, host-metered: writes verdict install-only (no telemetry is asked).
//   - runner Complete, adapter: fetches the verdict and writes pass or fail.
//
// An error (the Job exits 1) means no verdict could be obtained; the write-back records verdict-unavailable.
func Run(ctx context.Context, d Deps, c Config) error {
	// An adapter-metered run needs the login. Its Secret volume is optional so that an absent Secret does not hold the pod in
	// ContainerCreating until the Job's deadline: the check is made first, the cause is logged and the Job fails at once.
	var creds Creds
	hc := d.HTTP
	if !c.HostMetered {
		var err error
		if creds, err = d.Creds(); err != nil {
			if errors.Is(err, ErrCredMissing) {
				d.Log.Error("credential missing: "+c.EndpointSecret+"/"+c.ResultNamespace, "runId", c.RunID, "error", err.Error())
			}
			return fmt.Errorf("no verdict can be asked: %w", err)
		}
		// With TLS on the connection is encrypted or there is none: a missing or unusable CA, or an address that is not https, stops the
		// Job here, before anything is asked, and the call is never made over an open connection.
		if c.TLS {
			pool, err := LoadCA(c.CAFile)
			if err != nil {
				if errors.Is(err, ErrCertMissing) {
					d.Log.Error("certificate missing: ca.crt of ConfigMap "+c.CAConfigMap+"/"+c.ResultNamespace, "runId", c.RunID, "error", err.Error())
				}
				return fmt.Errorf("no verdict can be asked, TLS is on: %w", err)
			}
			if !strings.HasPrefix(creds.ServerURL, "https://") {
				return errors.New("no verdict can be asked: TLS is on and the endpoint secret key server-url is not an https address, so no call is made")
			}
			hc = TLSClient(d.HTTP, pool)
		}
	}
	state, err := waitRunner(ctx, d, c)
	if err != nil {
		return err
	}
	if state == "Failed" {
		d.Log.Info("the runner failed; the write-back reads its reason, no verdict is asked", "runId", c.RunID)
		return nil
	}
	if c.HostMetered {
		d.Log.Info("host-metered blueprint: install and health only, no telemetry verdict", "runId", c.RunID)
		return writeResult(ctx, d, c, Outcome{Verdict: "install-only", EvaluatedAt: time.Now().UTC().Format(time.RFC3339)})
	}
	declared, err := ParseDeclared(c.Declared)
	if err != nil {
		return fmt.Errorf("no verdict can be asked: %w", err)
	}
	var last error
	for i := 1; i <= c.Attempts; i++ {
		cctx, cancel := context.WithTimeout(ctx, c.CallTimeout)
		out, err := Fetch(cctx, hc, creds, c.RunID, c.Blueprint, declared, c.Deadline)
		cancel()
		if err == nil {
			d.Log.Info("verdict", "runId", c.RunID, "verdict", out.Verdict, "reason", out.Reason, "attempt", i)
			return writeResult(ctx, d, c, out)
		}
		if c.TLS {
			if refusal := TLSRefusal(err); refusal != nil {
				err = refusal
			}
		}
		last = err
		d.Log.Warn("verdict call failed", "runId", c.RunID, "attempt", i, "of", c.Attempts, "error", err.Error())
		if i < c.Attempts {
			if err := d.Sleep(ctx, c.RetryEvery); err != nil {
				return err
			}
		}
	}
	return fmt.Errorf("verdict-unavailable after %d attempts: %w", c.Attempts, last)
}

// waitRunner polls the runner Job until Complete or Failed.
func waitRunner(ctx context.Context, d Deps, c Config) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, c.WaitTimeout)
	defer cancel()
	for {
		job, err := d.Kube.BatchV1().Jobs(c.RunnerNamespace).Get(ctx, c.RunnerJob, metav1.GetOptions{})
		switch {
		case apierrors.IsNotFound(err):
			return "", errors.New("the runner Job is gone")
		case err != nil && ctx.Err() != nil:
			return "", fmt.Errorf("waiting for the runner Job: %w", ctx.Err())
		case err != nil:
			d.Log.Warn("cannot read the runner Job", "error", err.Error())
		default:
			for _, cond := range job.Status.Conditions {
				if cond.Status == corev1.ConditionTrue && (string(cond.Type) == "Complete" || string(cond.Type) == "Failed") {
					return string(cond.Type), nil
				}
			}
		}
		if err := d.Sleep(ctx, c.Poll); err != nil {
			return "", fmt.Errorf("waiting for the runner Job: %w", err)
		}
	}
}

func writeResult(ctx context.Context, d Deps, c Config, o Outcome) error {
	cm := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{
			Name:      ResultPrefix + c.RunID,
			Namespace: c.ResultNamespace,
			Labels: map[string]string{
				"krateo.io/sandbox-run-id":    c.RunID,
				"krateo.io/sandbox-blueprint": c.Blueprint,
				"cleanup.kyverno.io/ttl":      c.ResultTTL,
			},
		},
		Data: map[string]string{
			"schema":      "1",
			"runId":       c.RunID,
			"blueprint":   c.Blueprint,
			"verdict":     o.Verdict,
			"reason":      o.Reason,
			"evaluatedAt": o.EvaluatedAt,
			"deadline":    c.Deadline.Format(time.RFC3339),
		},
	}
	_, err := d.Kube.CoreV1().ConfigMaps(c.ResultNamespace).Create(ctx, cm, metav1.CreateOptions{})
	if apierrors.IsAlreadyExists(err) {
		// The first result wins; nobody else can write here.
		d.Log.Info("the result already exists, kept", "name", cm.Name)
		return nil
	}
	if err != nil {
		return fmt.Errorf("writing %s/%s: %w", c.ResultNamespace, cm.Name, err)
	}
	return nil
}
