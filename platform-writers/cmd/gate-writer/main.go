// gate-writer fills fixed admission-policy slots from the approved critical actions of blueprint records. It cannot create or delete anything:
// the chart creates the slots, and this program's rights name them one by one.
package main

import (
	"os"
	"strconv"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/gatewriter"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/events"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/kube"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/serve"
)

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func main() {
	levels, err := gatewriter.ParseLevels(os.Getenv("GATE_LEVELS"))
	if err != nil {
		serve.Log("error", "bad configuration", "err", err.Error())
		os.Exit(2)
	}
	slots, err := strconv.Atoi(env("GATE_SLOTS", "20"))
	if err != nil || slots < 1 || slots > 99 {
		serve.Log("error", "GATE_SLOTS must be 1 to 99")
		os.Exit(2)
	}
	every, err := time.ParseDuration(env("GATE_INTERVAL", "30s"))
	if err != nil || every < 5*time.Second {
		serve.Log("error", "GATE_INTERVAL must be a duration of at least 5s")
		os.Exit(2)
	}
	core, err := kube.InCluster()
	if err != nil {
		serve.Log("error", "no cluster client", "err", err.Error())
		os.Exit(1)
	}
	ns := env("POD_NAMESPACE", "")
	if ns == "" {
		serve.Log("error", "POD_NAMESPACE is required")
		os.Exit(2)
	}
	w := &gatewriter.Writer{
		Core: core, Levels: levels, Slots: slots, Namespace: ns,
		Records: &record.Reader{Core: core, Namespace: env("RECORD_NAMESPACE", "krateo-blueprint-records"), Prefix: env("RECORD_PREFIX", "blueprint-record-")},
		Events:  &events.Recorder{Core: core, Component: "gate-writer"},
	}
	ctx, stop := serve.Context()
	defer stop()
	h := serve.NewHealth()
	go h.Serve(ctx, env("HEALTH_ADDR", ":8081"))
	w.Run(ctx, every, h.Ready)
}
