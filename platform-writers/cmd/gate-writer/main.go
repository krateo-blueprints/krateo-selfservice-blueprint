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
	exempt, err := gatewriter.ParseExempt(os.Getenv("GATE_EXEMPT_GROUPS"))
	if err != nil {
		serve.Log("error", "bad configuration", "err", err.Error())
		os.Exit(2)
	}
	levels = levels.WithExempt(exempt)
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
	// One call may take at most GATE_CLIENT_TIMEOUT, and one round at most GATE_ROUND_DEADLINE: an API server that accepts a connection and never answers
	// must make the program abstain and say so, not hang it (the health endpoint would still answer ok). 20 requests a second: a round with 99 slots is about
	// 200 reads, which at the default 5 a second would be longer than the interval.
	timeout, err := time.ParseDuration(env("GATE_CLIENT_TIMEOUT", "15s"))
	if err != nil || timeout < time.Second {
		serve.Log("error", "GATE_CLIENT_TIMEOUT must be a duration of at least 1s")
		os.Exit(2)
	}
	deadline, err := time.ParseDuration(env("GATE_ROUND_DEADLINE", "60s"))
	if err != nil || deadline < timeout {
		serve.Log("error", "GATE_ROUND_DEADLINE must be a duration of at least GATE_CLIENT_TIMEOUT")
		os.Exit(2)
	}
	core, err := kube.InClusterWith(timeout, 20, 40)
	if err != nil {
		serve.Log("error", "no cluster client", "err", err.Error())
		os.Exit(1)
	}
	ns := env("POD_NAMESPACE", "")
	if ns == "" {
		serve.Log("error", "POD_NAMESPACE is required")
		os.Exit(2)
	}
	consoles, err := gatewriter.ParseConsoles(os.Getenv("CONSOLE_LEVELS_NAMESPACE"), os.Getenv("CONSOLE_REPORTS_NAMESPACE"), os.Getenv("CONSOLE_WRITERS"), os.Getenv("REPORTS_POLICY"), os.Getenv("CONSOLE_LEVELS_APPLY"))
	if err != nil {
		serve.Log("error", "bad configuration", "err", err.Error())
		os.Exit(2)
	}
	w := &gatewriter.Writer{
		Consoles: consoles,
		Core:     core, Levels: levels, Slots: slots, Namespace: ns, RoundDeadline: deadline, StatusTimeout: timeout,
		Records: &record.Reader{Core: core, Namespace: env("RECORD_NAMESPACE", "krateo-blueprint-records"), Prefix: env("RECORD_PREFIX", "blueprint-record-")},
		Events:  &events.Recorder{Core: core, Component: "gate-writer"},
	}
	if os.Getenv("REPORT") == "true" {
		dyn, err := kube.InClusterDynamic(timeout, 5, 10)
		if err != nil {
			serve.Log("error", "no cluster client", "err", err.Error())
			os.Exit(1)
		}
		w.Report = &gatewriter.Report{Client: dyn, Now: time.Now}
	}
	ctx, stop := serve.Context()
	defer stop()
	h := serve.NewHealth()
	go h.Serve(ctx, env("HEALTH_ADDR", ":8081"))
	w.Run(ctx, every, h.Ready)
}
