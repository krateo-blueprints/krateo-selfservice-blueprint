// Command runner is the blueprint sandbox runner: it pulls one chart by digest, installs it into its run namespace
// next to a per-run telemetry collector, holds until the verdict window ends, and reports a failure as a reason
// token on its own pod. See docs/blueprint-sandbox.md, "Runner".
//
// Exit codes: 0 the run held to the end, 1 a failure with a reason (the pod is annotated first), 2 an internal
// error with none (the platform then records runner-failed).
package main

import (
	"context"
	"errors"
	"fmt"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/redact"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/cli-runtime/pkg/genericclioptions"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/config"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/descriptor"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/images"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/pull"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/runner"
)

// reasonAnnotation is the pod annotation the platform reads the reason from.
const reasonAnnotation = "krateo.io/sandbox-reason"

func main() { os.Exit(run()) }

func run() int {
	secrets := &redact.Set{} // the typed test values, once the run has read them: never in a log line
	log := slog.New(redact.Handler(slog.NewJSONHandler(os.Stdout, nil), secrets))
	cfg, err := config.Load(os.Getenv)
	if err != nil {
		log.Error("invalid environment (platform defect)", "error", err.Error())
		return 2
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	cacheDir := os.TempDir() + "/kube-cache"
	flags := genericclioptions.NewConfigFlags(false)
	flags.Namespace = &cfg.RunNamespace
	flags.CacheDir = &cacheDir
	live, err := runner.NewLive(flags, cfg.RunNamespace)
	if err != nil {
		log.Error("cannot reach the cluster", "error", err.Error())
		return 2
	}
	checker, err := live.Checker()
	if err != nil {
		log.Error("cannot build the readiness checker", "error", err.Error())
		return 2
	}
	e := &runner.Env{
		Cfg:        cfg,
		Puller:     pull.Router{OCI: &pull.Fetcher{PlainHTTP: cfg.PlainHTTPRegistries}, Repo: &pull.RepoFetcher{}},
		Cluster:    live,
		Installer:  live.Installer(),
		Ready:      checker,
		Descriptor: descriptor.ConfigMapWriter{Kube: live.Kube},
		Contract:   descriptor.ConfigMapLister{Kube: live.Kube},
		Probe:      images.Anonymous(cfg.PlainHTTPRegistries),
		Clock:      runner.SystemClock{},
		Log:        log,
		Secrets:    secrets,
		Phase:      runner.PodPhase{Kube: live.Kube, Namespace: cfg.PodNamespace, Pod: cfg.Pod},
		Typed:      runner.EnvTyped{Doc: cfg.TypedValuesDoc},
		Annotate:   runner.PodAnnotator{Kube: live.Kube, Namespace: cfg.PodNamespace, Pod: cfg.Pod},
	}

	err = runner.Run(ctx, e)
	var re *reason.Error
	switch {
	case err == nil:
		log.Info("held to the end of the window", "deadline", cfg.Deadline, "settle", cfg.Settle.String())
		return 0
	case errors.As(err, &re):
		log.Error("run failed", "reason", re.Token, "error", re.Error())
		patch := fmt.Sprintf(`{"metadata":{"annotations":{%q:%q}}}`, reasonAnnotation, re.Token)
		_, perr := live.Kube.CoreV1().Pods(cfg.PodNamespace).Patch(context.Background(), cfg.Pod, types.MergePatchType,
			[]byte(patch), metav1.PatchOptions{})
		if perr != nil {
			log.Error("could not set the reason on the pod", "error", perr.Error())
			return 2
		}
		return 1
	default:
		log.Error("internal error", "error", err.Error())
		return 2
	}
}
