// Command backup-copier keeps a write-once destination bucket a faithful copy of a source bucket (see ../../README.md and
// docs/backup-copy.md). One run copies one job and prints one JSON line on stdout; free text goes to stderr.
//
// Exit codes: 0 the run is ok, 1 the run failed (the line says why), 2 the configuration is invalid (no line: nothing ran).
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/config"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

func main() { os.Exit(run()) }

func run() int {
	log := slog.New(slog.NewTextHandler(os.Stderr, nil))
	job, err := config.Load(os.Getenv)
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid configuration:\n%v\n", err)
		return 2
	}
	if job.Copy.RunID == "" {
		job.Copy.RunID = fmt.Sprintf("%s-%d", job.Copy.Job, time.Now().Unix())
	}
	src, err := store.NewS3(job.Src)
	if err != nil {
		fmt.Fprintf(os.Stderr, "source: %v\n", err)
		return 2
	}
	dst, err := store.NewS3(job.Dst)
	if err != nil {
		fmt.Fprintf(os.Stderr, "destination: %v\n", err)
		return 2
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	c := &copier.Copier{Src: src, Dst: dst, Log: log, Conf: job.Copy}
	res := c.Run(ctx)
	line, _ := json.Marshal(res)
	fmt.Println(string(line))
	if res.Result != "ok" {
		return 1
	}
	return 0
}
