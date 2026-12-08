// Command verdict is the platform's verdict Job. It waits for the run's runner Job to end, fetches the run's verdict
// from ClickHouse's /sandbox-verdict endpoint (adapter-metered blueprints) and writes ConfigMap sandbox-verdict-<runId>.
// See docs/blueprint-sandbox.md, "The verdict Job".
//
// Exit codes: 0 done (a result written, or nothing to write because the runner failed), 1 no verdict could be obtained,
// 2 invalid input.
package main

import (
	"context"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"

	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/verdict"
)

func main() { os.Exit(run()) }

func run() int {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	cfg, err := verdict.LoadConfig(os.Getenv)
	if err != nil {
		log.Error("invalid environment (platform defect)", "error", err.Error())
		return 2
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	rc, err := rest.InClusterConfig()
	if err != nil {
		log.Error("not in a cluster", "error", err.Error())
		return 2
	}
	kube, err := kubernetes.NewForConfig(rc)
	if err != nil {
		log.Error("cannot build the client", "error", err.Error())
		return 2
	}
	d := verdict.Deps{
		Kube:  kube,
		HTTP:  &http.Client{},
		Log:   log,
		Sleep: verdict.Sleep,
		Creds: func() (verdict.Creds, error) { return verdict.LoadCreds(cfg.CredsDir) },
	}
	if err := verdict.Run(ctx, d, cfg); err != nil {
		log.Error("no verdict", "error", err.Error())
		return 1
	}
	return 0
}
